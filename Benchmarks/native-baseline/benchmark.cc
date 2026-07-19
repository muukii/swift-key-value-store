// Copyright 2026.
//
// A native, end-to-end baseline runner that feeds identical deterministic
// bytes to LevelDB's public C API and Apple's system SQLite implementation.

#include <leveldb/c.h>
#include <sqlite3.h>
#include <dirent.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iomanip>
#include <iostream>
#include <limits>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

constexpr std::size_t kLevelDBCacheBytes = 8 * 1024 * 1024;
constexpr std::size_t kLevelDBWriteBufferBytes = 4 * 1024 * 1024;
constexpr std::size_t kStorageBlockBytes = 4 * 1024;
constexpr int kBloomBitsPerKey = 10;
constexpr std::size_t kWarmupOperationLimit = 1000;
constexpr std::uint64_t kFNVOffsetBasis = 1469598103934665603ULL;
constexpr std::uint64_t kFNVPrime = 1099511628211ULL;

/// Identifies the storage implementation exercised by a benchmark process.
enum class EngineKind {
  levelDB,
  sqlite,
};

/// Identifies the deterministic operation trace to execute.
enum class WorkloadKind {
  fillSequential,
  fillRandom,
  readRandom,
  overwrite,
  mixed,
};

/// Defines the persistence guarantee requested at each write-batch boundary.
enum class Durability {
  buffered,
  strict,
};

/// Defines one logical operation in a fully generated workload trace.
struct Operation {
  enum class Kind : std::uint8_t {
    get,
    put,
    erase,
  };

  Kind kind;
  std::size_t keyIndex;
  std::uint8_t valueVariant;
};

/// Stores validated command-line settings for one benchmark invocation.
struct Configuration {
  EngineKind engine = EngineKind::levelDB;
  WorkloadKind workload = WorkloadKind::fillSequential;
  Durability durability = Durability::buffered;
  std::string path;
  std::size_t entries = 100000;
  std::size_t valueSize = 1024;
  std::size_t batchSize = 1;
  std::uint64_t seed = 301;
  bool reuseExisting = false;
  bool verifyChecksums = false;
  bool hasEngine = false;
  bool hasWorkload = false;
};

/// A non-owning byte span whose storage remains stable during a benchmark.
struct Bytes {
  const char* data;
  std::size_t size;
};

/// SplitMix64 with explicitly defined overflow and output behavior.
class SplitMix64 {
 public:
  explicit SplitMix64(std::uint64_t seed) : state_(seed) {}

  std::uint64_t next() {
    std::uint64_t value = (state_ += 0x9E3779B97F4A7C15ULL);
    value = (value ^ (value >> 30U)) * 0xBF58476D1CE4E5B9ULL;
    value = (value ^ (value >> 27U)) * 0x94D049BB133111EBULL;
    return value ^ (value >> 31U);
  }

 private:
  std::uint64_t state_;
};

void mixChecksum(std::uint64_t* checksum, const void* bytes, std::size_t size) {
  const auto* cursor = static_cast<const unsigned char*>(bytes);
  for (std::size_t index = 0; index < size; ++index) {
    *checksum ^= cursor[index];
    *checksum *= kFNVPrime;
  }
}

void mixChecksum(std::uint64_t* checksum, std::uint64_t value) {
  unsigned char bytes[sizeof(value)];
  for (std::size_t index = 0; index < sizeof(value); ++index) {
    bytes[index] = static_cast<unsigned char>(value >> (index * 8U));
  }
  mixChecksum(checksum, bytes, sizeof(bytes));
}

/// Owns every key and value byte used by a run.
///
/// Keys contain the index as UInt64 big-endian followed by the seed as UInt64
/// little-endian. Four shared value variants are generated from consecutive
/// little-endian SplitMix64 words using `seed ^ variant`.
class Dataset {
 public:
  Dataset(std::size_t entryCount, std::size_t valueSize, std::uint64_t seed)
      : valueSize_(valueSize), seed_(seed), keys_(entryCount) {
    generateKeys();
    generateValues();
    calculateFingerprint();
  }

  std::size_t entryCount() const { return keys_.size(); }
  std::size_t valueSize() const { return valueSize_; }
  std::uint64_t seed() const { return seed_; }
  std::uint64_t fingerprint() const { return fingerprint_; }

  Bytes key(std::size_t index) const {
    const auto& key = keys_.at(index);
    return {key.data(), key.size()};
  }

  Bytes value(std::uint8_t variant) const {
    const auto& value = values_.at(variant & 3U);
    return {value.data(), value.size()};
  }

 private:
  void generateKeys() {
    for (std::size_t index = 0; index < keys_.size(); ++index) {
      auto& key = keys_[index];
      const auto indexValue = static_cast<std::uint64_t>(index);

      for (std::size_t byte = 0; byte < sizeof(std::uint64_t); ++byte) {
        key[byte] = static_cast<char>(
            indexValue >> ((sizeof(std::uint64_t) - byte - 1U) * 8U));
        key[sizeof(std::uint64_t) + byte] =
            static_cast<char>(seed_ >> (byte * 8U));
      }
    }
  }

  void generateValues() {
    for (std::uint8_t variant = 0; variant < values_.size(); ++variant) {
      auto& value = values_[variant];
      value.resize(valueSize_);
      SplitMix64 random(seed_ ^ static_cast<std::uint64_t>(variant));

      std::size_t offset = 0;
      while (offset < value.size()) {
        const std::uint64_t word = random.next();
        for (std::size_t byte = 0;
             byte < sizeof(word) && offset < value.size(); ++byte, ++offset) {
          value[offset] = static_cast<char>(word >> (byte * 8U));
        }
      }
    }
  }

  void calculateFingerprint() {
    fingerprint_ = kFNVOffsetBasis;
    for (const auto& key : keys_) {
      mixChecksum(&fingerprint_, key.data(), key.size());
    }
    for (const auto& value : values_) {
      mixChecksum(&fingerprint_, value.data(), value.size());
    }
  }

  std::size_t valueSize_;
  std::uint64_t seed_;
  std::vector<std::array<char, 16>> keys_;
  std::array<std::vector<char>, 4> values_;
  std::uint64_t fingerprint_ = kFNVOffsetBasis;
};

/// Describes one mutation passed to an engine's atomic write API.
struct Mutation {
  Operation::Kind kind;
  Bytes key;
  Bytes value;
};

/// Type-erased storage operations shared by both native adapters.
class Engine {
 public:
  virtual ~Engine() = default;

  virtual std::string_view name() const = 0;
  virtual std::string_view version() const = 0;
  virtual void open(const std::string& path, bool reset) = 0;
  virtual void close() = 0;
  virtual void destroyStorage(const std::string& path) = 0;
  virtual void write(const std::vector<Mutation>& mutations) = 0;
  virtual bool get(Bytes key, std::string* value) = 0;
};

std::runtime_error levelDBError(const char* context, char* error) {
  std::string message(context);
  message.append(": ");
  message.append(error == nullptr ? "unknown LevelDB error" : error);
  if (error != nullptr) {
    leveldb_free(error);
  }
  return std::runtime_error(message);
}

/// Adapts LevelDB's supported public C ABI to the benchmark engine contract.
class LevelDBEngine final : public Engine {
 public:
  LevelDBEngine(Durability durability, bool verifyChecksums) {
    options_ = leveldb_options_create();
    readOptions_ = leveldb_readoptions_create();
    writeOptions_ = leveldb_writeoptions_create();
    cache_ = leveldb_cache_create_lru(kLevelDBCacheBytes);
    filter_ = leveldb_filterpolicy_create_bloom(kBloomBitsPerKey);

    if (options_ == nullptr || readOptions_ == nullptr ||
        writeOptions_ == nullptr || cache_ == nullptr || filter_ == nullptr) {
      throw std::runtime_error("Failed to allocate LevelDB options");
    }

    leveldb_options_set_create_if_missing(options_, 1);
    leveldb_options_set_write_buffer_size(options_,
                                          kLevelDBWriteBufferBytes);
    leveldb_options_set_block_size(options_, kStorageBlockBytes);
    leveldb_options_set_cache(options_, cache_);
    leveldb_options_set_filter_policy(options_, filter_);
    leveldb_options_set_compression(options_, leveldb_no_compression);
    leveldb_readoptions_set_verify_checksums(readOptions_,
                                             verifyChecksums ? 1 : 0);
    leveldb_writeoptions_set_sync(
        writeOptions_, durability == Durability::strict ? 1 : 0);
  }

  ~LevelDBEngine() override {
    close();
    if (readOptions_ != nullptr) {
      leveldb_readoptions_destroy(readOptions_);
    }
    if (writeOptions_ != nullptr) {
      leveldb_writeoptions_destroy(writeOptions_);
    }
    if (options_ != nullptr) {
      leveldb_options_destroy(options_);
    }
    if (filter_ != nullptr) {
      leveldb_filterpolicy_destroy(filter_);
    }
    if (cache_ != nullptr) {
      leveldb_cache_destroy(cache_);
    }
  }

  std::string_view name() const override { return "leveldb"; }

  std::string_view version() const override {
    if (version_.empty()) {
      version_ = std::to_string(leveldb_major_version()) + "." +
                 std::to_string(leveldb_minor_version());
    }
    return version_;
  }

  void open(const std::string& path, bool reset) override {
    close();
    if (reset) {
      destroyStorage(path);
    }

    char* error = nullptr;
    database_ = leveldb_open(options_, path.c_str(), &error);
    if (error != nullptr || database_ == nullptr) {
      throw levelDBError("leveldb_open", error);
    }
  }

  void close() override {
    if (database_ != nullptr) {
      leveldb_close(database_);
      database_ = nullptr;
    }
  }

  void destroyStorage(const std::string& path) override {
    char* error = nullptr;
    leveldb_destroy_db(options_, path.c_str(), &error);
    if (error != nullptr) {
      throw levelDBError("leveldb_destroy_db", error);
    }
  }

  void write(const std::vector<Mutation>& mutations) override {
    leveldb_writebatch_t* batch = leveldb_writebatch_create();
    if (batch == nullptr) {
      throw std::runtime_error("leveldb_writebatch_create failed");
    }

    for (const Mutation& mutation : mutations) {
      if (mutation.kind == Operation::Kind::erase) {
        leveldb_writebatch_delete(batch, mutation.key.data,
                                  mutation.key.size);
      } else {
        leveldb_writebatch_put(batch, mutation.key.data, mutation.key.size,
                               mutation.value.data, mutation.value.size);
      }
    }

    char* error = nullptr;
    leveldb_write(database_, writeOptions_, batch, &error);
    leveldb_writebatch_destroy(batch);
    if (error != nullptr) {
      throw levelDBError("leveldb_write", error);
    }
  }

  bool get(Bytes key, std::string* value) override {
    std::size_t valueLength = 0;
    char* error = nullptr;
    char* result = leveldb_get(database_, readOptions_, key.data, key.size,
                               &valueLength, &error);
    if (error != nullptr) {
      throw levelDBError("leveldb_get", error);
    }
    if (result == nullptr) {
      value->clear();
      return false;
    }

    value->assign(result, valueLength);
    leveldb_free(result);
    return true;
  }

 private:
  leveldb_t* database_ = nullptr;
  leveldb_options_t* options_ = nullptr;
  leveldb_readoptions_t* readOptions_ = nullptr;
  leveldb_writeoptions_t* writeOptions_ = nullptr;
  leveldb_cache_t* cache_ = nullptr;
  leveldb_filterpolicy_t* filter_ = nullptr;
  mutable std::string version_;
};

std::runtime_error sqliteError(sqlite3* database, std::string_view context,
                               int result) {
  std::string message(context);
  message.append(": ");
  message.append(database == nullptr ? sqlite3_errstr(result)
                                     : sqlite3_errmsg(database));
  message.append(" (code ");
  message.append(std::to_string(result));
  message.push_back(')');
  return std::runtime_error(message);
}

/// Adapts one SQLite connection and prepared-statement set to the engine API.
class SQLiteEngine final : public Engine {
 public:
  explicit SQLiteEngine(Durability durability) : durability_(durability) {}

  ~SQLiteEngine() override {
    try {
      close();
    } catch (...) {
      // Destructors cannot report cleanup failures. Explicit closes do.
    }
  }

  std::string_view name() const override { return "sqlite"; }
  std::string_view version() const override { return sqlite3_libversion(); }

  void open(const std::string& path, bool reset) override {
    close();
    if (reset) {
      destroyStorage(path);
    }

    const int openResult = sqlite3_open_v2(
        path.c_str(), &database_, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE |
                                      SQLITE_OPEN_NOMUTEX,
        nullptr);
    if (openResult != SQLITE_OK) {
      const std::runtime_error error =
          sqliteError(database_, "sqlite3_open_v2", openResult);
      if (database_ != nullptr) {
        sqlite3_close_v2(database_);
        database_ = nullptr;
      }
      throw error;
    }

    execute("PRAGMA page_size=4096");
    execute("PRAGMA journal_mode=WAL");
    execute("PRAGMA cache_size=-8192");
    execute("PRAGMA mmap_size=0");
    execute("PRAGMA temp_store=MEMORY");
    execute("PRAGMA wal_autocheckpoint=1000");
    execute("PRAGMA locking_mode=NORMAL");

    if (durability_ == Durability::strict) {
      execute("PRAGMA synchronous=FULL");
      execute("PRAGMA fullfsync=ON");
      execute("PRAGMA checkpoint_fullfsync=ON");
    } else {
      execute("PRAGMA synchronous=NORMAL");
      execute("PRAGMA fullfsync=OFF");
      execute("PRAGMA checkpoint_fullfsync=OFF");
    }

    execute("CREATE TABLE IF NOT EXISTS kv ("
            "key BLOB PRIMARY KEY, "
            "value BLOB NOT NULL"
            ") WITHOUT ROWID");

    prepare("SELECT value FROM kv WHERE key=?1", &getStatement_);
    prepare("INSERT INTO kv(key, value) VALUES(?1, ?2) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            &putStatement_);
    prepare("DELETE FROM kv WHERE key=?1", &deleteStatement_);
  }

  void close() override {
    finalize(&getStatement_);
    finalize(&putStatement_);
    finalize(&deleteStatement_);

    if (database_ != nullptr) {
      sqlite3* database = database_;
      database_ = nullptr;
      const int result = sqlite3_close(database);
      if (result != SQLITE_OK) {
        throw sqliteError(database, "sqlite3_close", result);
      }
    }
  }

  void destroyStorage(const std::string& path) override {
    removeFile(path);
    removeFile(path + "-wal");
    removeFile(path + "-shm");
    removeFile(path + "-journal");
  }

  void write(const std::vector<Mutation>& mutations) override {
    execute("BEGIN IMMEDIATE TRANSACTION");
    try {
      for (const Mutation& mutation : mutations) {
        if (mutation.kind == Operation::Kind::erase) {
          bindBlob(deleteStatement_, 1, mutation.key);
          stepToCompletion(deleteStatement_, "sqlite delete");
          reset(deleteStatement_);
        } else {
          bindBlob(putStatement_, 1, mutation.key);
          bindBlob(putStatement_, 2, mutation.value);
          stepToCompletion(putStatement_, "sqlite put");
          reset(putStatement_);
        }
      }
      execute("COMMIT");
    } catch (...) {
      try {
        execute("ROLLBACK");
      } catch (...) {
        // Preserve the operation failure that caused the rollback.
      }
      throw;
    }
  }

  bool get(Bytes key, std::string* value) override {
    bindBlob(getStatement_, 1, key);
    const int result = sqlite3_step(getStatement_);

    if (result == SQLITE_ROW) {
      const int length = sqlite3_column_bytes(getStatement_, 0);
      const void* bytes = sqlite3_column_blob(getStatement_, 0);
      value->assign(static_cast<const char*>(bytes),
                    static_cast<std::size_t>(length));
      reset(getStatement_);
      return true;
    }
    if (result == SQLITE_DONE) {
      value->clear();
      reset(getStatement_);
      return false;
    }

    const std::runtime_error error =
        sqliteError(database_, "sqlite get", result);
    sqlite3_reset(getStatement_);
    sqlite3_clear_bindings(getStatement_);
    throw error;
  }

 private:
  void execute(const char* sql) {
    char* errorMessage = nullptr;
    const int result =
        sqlite3_exec(database_, sql, nullptr, nullptr, &errorMessage);
    if (result != SQLITE_OK) {
      std::string message = errorMessage == nullptr
                                ? sqlite3_errmsg(database_)
                                : errorMessage;
      sqlite3_free(errorMessage);
      throw std::runtime_error(std::string("sqlite3_exec: ") + message);
    }
  }

  void prepare(const char* sql, sqlite3_stmt** statement) {
    const int result = sqlite3_prepare_v2(database_, sql, -1, statement,
                                          nullptr);
    if (result != SQLITE_OK) {
      throw sqliteError(database_, "sqlite3_prepare_v2", result);
    }
  }

  void bindBlob(sqlite3_stmt* statement, int index, Bytes bytes) {
    const int result = sqlite3_bind_blob(
        statement, index, bytes.data, static_cast<int>(bytes.size),
        SQLITE_STATIC);
    if (result != SQLITE_OK) {
      throw sqliteError(database_, "sqlite3_bind_blob", result);
    }
  }

  void stepToCompletion(sqlite3_stmt* statement, const char* context) {
    const int result = sqlite3_step(statement);
    if (result != SQLITE_DONE) {
      throw sqliteError(database_, context, result);
    }
  }

  void reset(sqlite3_stmt* statement) {
    const int resetResult = sqlite3_reset(statement);
    const int clearResult = sqlite3_clear_bindings(statement);
    if (resetResult != SQLITE_OK) {
      throw sqliteError(database_, "sqlite3_reset", resetResult);
    }
    if (clearResult != SQLITE_OK) {
      throw sqliteError(database_, "sqlite3_clear_bindings", clearResult);
    }
  }

  void finalize(sqlite3_stmt** statement) {
    if (*statement != nullptr) {
      sqlite3_finalize(*statement);
      *statement = nullptr;
    }
  }

  static void removeFile(const std::string& path) {
    errno = 0;
    if (std::remove(path.c_str()) != 0 && errno != ENOENT) {
      throw std::runtime_error("Unable to remove " + path + ": " +
                               std::strerror(errno));
    }
  }

  Durability durability_;
  sqlite3* database_ = nullptr;
  sqlite3_stmt* getStatement_ = nullptr;
  sqlite3_stmt* putStatement_ = nullptr;
  sqlite3_stmt* deleteStatement_ = nullptr;
};

bool requiresPrefill(WorkloadKind workload) {
  return workload == WorkloadKind::readRandom ||
         workload == WorkloadKind::overwrite ||
         workload == WorkloadKind::mixed;
}

std::vector<Operation> makeOperations(WorkloadKind workload,
                                      std::size_t operationCount,
                                      std::size_t keyCount,
                                      std::uint64_t seed) {
  std::vector<Operation> operations;
  operations.reserve(operationCount);
  SplitMix64 random(seed);

  if (workload == WorkloadKind::fillSequential) {
    for (std::size_t step = 0; step < operationCount; ++step) {
      const std::size_t keyIndex = step % keyCount;
      operations.push_back({Operation::Kind::put, keyIndex,
                            static_cast<std::uint8_t>(keyIndex & 3U)});
    }
    return operations;
  }

  if (workload == WorkloadKind::fillRandom) {
    std::vector<std::size_t> order(keyCount);
    for (std::size_t index = 0; index < keyCount; ++index) {
      order[index] = index;
    }
    for (std::size_t remaining = order.size(); remaining > 1; --remaining) {
      const std::size_t swapIndex =
          static_cast<std::size_t>(random.next() % remaining);
      std::swap(order[remaining - 1], order[swapIndex]);
    }
    for (std::size_t step = 0; step < operationCount; ++step) {
      const std::size_t keyIndex = order[step % order.size()];
      operations.push_back({Operation::Kind::put, keyIndex,
                            static_cast<std::uint8_t>(keyIndex & 3U)});
    }
    return operations;
  }

  for (std::size_t step = 0; step < operationCount; ++step) {
    if (workload == WorkloadKind::readRandom) {
      const std::size_t keyIndex =
          static_cast<std::size_t>(random.next() % keyCount);
      operations.push_back({Operation::Kind::get, keyIndex, 0});
    } else if (workload == WorkloadKind::overwrite) {
      const std::size_t keyIndex =
          static_cast<std::size_t>(random.next() % keyCount);
      operations.push_back({Operation::Kind::put, keyIndex,
                            static_cast<std::uint8_t>(step & 3U)});
    } else {
      const std::uint64_t operationRoll = random.next() % 10U;
      const std::size_t keyIndex =
          static_cast<std::size_t>(random.next() % keyCount);
      if (operationRoll == 0) {
        operations.push_back({Operation::Kind::erase, keyIndex, 0});
      } else if (operationRoll <= 2) {
        operations.push_back({Operation::Kind::put, keyIndex,
                              static_cast<std::uint8_t>(step & 3U)});
      } else {
        operations.push_back({Operation::Kind::get, keyIndex, 0});
      }
    }
  }
  return operations;
}

void prefill(Engine* engine, const Dataset& dataset, std::size_t batchSize) {
  std::vector<Mutation> mutations;
  mutations.reserve(std::min(batchSize, dataset.entryCount()));

  for (std::size_t start = 0; start < dataset.entryCount();) {
    mutations.clear();
    const std::size_t end =
        start + std::min(batchSize, dataset.entryCount() - start);
    for (std::size_t index = start; index < end; ++index) {
      mutations.push_back({Operation::Kind::put, dataset.key(index),
                           dataset.value(
                               static_cast<std::uint8_t>(index & 3U))});
    }
    engine->write(mutations);
    start = end;
  }
}

/// Tracks the value expected for each key after every committed batch.
struct ExpectedState {
  explicit ExpectedState(std::size_t entryCount, bool prefilled)
      : exists(entryCount, prefilled ? 1U : 0U), variants(entryCount, 0) {
    if (prefilled) {
      for (std::size_t index = 0; index < entryCount; ++index) {
        variants[index] = static_cast<std::uint8_t>(index & 3U);
      }
    }
  }

  std::vector<std::uint8_t> exists;
  std::vector<std::uint8_t> variants;
};

/// Stores latency samples and integrity state produced by a workload.
struct Measurement {
  std::vector<double> batchMicroseconds;
  std::uint64_t measuredNanoseconds = 0;
  std::uint64_t checksum = kFNVOffsetBasis;
};

/// Stores wall-clock durations for lifecycle stages outside batch latency.
struct StageMeasurements {
  std::uint64_t resetNanoseconds = 0;
  std::uint64_t prefillOpenNanoseconds = 0;
  std::uint64_t prefillOperationNanoseconds = 0;
  std::uint64_t prefillCloseNanoseconds = 0;
  std::uint64_t openNanoseconds = 0;
  std::uint64_t operationNanoseconds = 0;
  std::uint64_t closeNanoseconds = 0;

  std::uint64_t prefillNanoseconds() const {
    return prefillOpenNanoseconds + prefillOperationNanoseconds +
           prefillCloseNanoseconds;
  }
};

/// Summarizes regular files belonging to a closed database.
struct StorageFootprint {
  std::uint64_t logicalBytes = 0;
  std::uint64_t allocatedBytes = 0;
  std::uint64_t fileCount = 0;
};

struct ExpectedRead {
  bool found;
  std::uint8_t variant;
};

struct ReadResult {
  bool found;
  std::string value;
};

void validateRead(const Dataset& dataset, const ExpectedRead& expected,
                  const ReadResult& result) {
  if (expected.found != result.found) {
    throw std::runtime_error("Read presence did not match expected state");
  }
  if (!expected.found) {
    return;
  }

  const Bytes expectedValue = dataset.value(expected.variant);
  if (result.value.size() != expectedValue.size ||
      std::memcmp(result.value.data(), expectedValue.data,
                  expectedValue.size) != 0) {
    throw std::runtime_error("Read value did not match deterministic bytes");
  }
}

/// Executes reads against state at the start of each batch, then atomically
/// commits that batch's mutations in trace order. This gives mixed workloads
/// identical visibility semantics despite the LevelDB C API not supporting
/// reads inside a WriteBatch.
Measurement executeOperations(Engine* engine, const Dataset& dataset,
                              const std::vector<Operation>& operations,
                              std::size_t batchSize, bool startsPrefilled,
                              bool collectLatency) {
  Measurement measurement;
  measurement.checksum = dataset.fingerprint();
  if (collectLatency) {
    const std::size_t batchCount =
        operations.size() / batchSize +
        (operations.size() % batchSize == 0 ? 0U : 1U);
    measurement.batchMicroseconds.reserve(batchCount);
  }

  ExpectedState state(dataset.entryCount(), startsPrefilled);

  std::vector<Mutation> mutations;
  std::vector<ExpectedRead> expectedReads;
  std::vector<ReadResult> readResults;
  const std::size_t maximumBatchSize =
      std::min(batchSize, operations.size());
  mutations.reserve(maximumBatchSize);
  expectedReads.reserve(maximumBatchSize);
  readResults.reserve(maximumBatchSize);

  for (std::size_t start = 0; start < operations.size();) {
    const std::size_t end =
        start + std::min(batchSize, operations.size() - start);
    mutations.clear();
    expectedReads.clear();
    readResults.clear();

    for (std::size_t index = start; index < end; ++index) {
      const Operation& operation = operations[index];
      if (operation.kind == Operation::Kind::get) {
        expectedReads.push_back(
            {state.exists[operation.keyIndex] != 0,
             state.variants[operation.keyIndex]});
      } else {
        mutations.push_back(
            {operation.kind, dataset.key(operation.keyIndex),
             dataset.value(operation.valueVariant)});
      }
    }

    const auto batchStart = std::chrono::steady_clock::now();
    for (std::size_t index = start; index < end; ++index) {
      const Operation& operation = operations[index];
      if (operation.kind == Operation::Kind::get) {
        ReadResult result;
        result.found =
            engine->get(dataset.key(operation.keyIndex), &result.value);
        readResults.push_back(std::move(result));
      }
    }
    if (!mutations.empty()) {
      engine->write(mutations);
    }
    const auto batchEnd = std::chrono::steady_clock::now();

    const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(
        batchEnd - batchStart);
    measurement.measuredNanoseconds +=
        static_cast<std::uint64_t>(elapsed.count());
    if (collectLatency) {
      measurement.batchMicroseconds.push_back(
          static_cast<double>(elapsed.count()) / 1000.0);
    }

    for (std::size_t index = 0; index < readResults.size(); ++index) {
      validateRead(dataset, expectedReads[index], readResults[index]);
      mixChecksum(&measurement.checksum,
                  readResults[index].found ? 1U : 0U);
      mixChecksum(&measurement.checksum, readResults[index].value.data(),
                  readResults[index].value.size());
    }

    for (std::size_t index = start; index < end; ++index) {
      const Operation& operation = operations[index];
      mixChecksum(&measurement.checksum,
                  static_cast<std::uint64_t>(operation.kind));
      mixChecksum(&measurement.checksum,
                  static_cast<std::uint64_t>(operation.keyIndex));
      mixChecksum(&measurement.checksum,
                  static_cast<std::uint64_t>(operation.valueVariant));

      if (operation.kind == Operation::Kind::put) {
        state.exists[operation.keyIndex] = 1;
        state.variants[operation.keyIndex] = operation.valueVariant;
      } else if (operation.kind == Operation::Kind::erase) {
        state.exists[operation.keyIndex] = 0;
      }
    }
    start = end;
  }

  return measurement;
}

void runWarmup(Engine* engine, const Configuration& configuration) {
  const std::size_t warmupCount =
      std::min(configuration.entries, kWarmupOperationLimit);
  Dataset dataset(warmupCount, configuration.valueSize, configuration.seed);
  const std::vector<Operation> operations = makeOperations(
      configuration.workload, warmupCount, warmupCount, configuration.seed);
  const std::string warmupPath = configuration.path + ".warmup-" +
                                 std::to_string(static_cast<long>(getpid()));

  engine->open(warmupPath, true);
  if (requiresPrefill(configuration.workload)) {
    prefill(engine, dataset, configuration.batchSize);
    engine->close();
    engine->open(warmupPath, false);
  }
  executeOperations(engine, dataset, operations, configuration.batchSize,
                    requiresPrefill(configuration.workload), false);
  engine->close();
  engine->destroyStorage(warmupPath);
}

double percentile(const std::vector<double>& sortedSamples,
                  double probability) {
  if (sortedSamples.empty()) {
    return 0;
  }
  const auto rank = static_cast<std::size_t>(
      std::ceil(probability * static_cast<double>(sortedSamples.size())));
  const std::size_t index = std::max<std::size_t>(rank, 1U) - 1U;
  return sortedSamples[std::min(index, sortedSamples.size() - 1U)];
}

template <typename OperationBody>
std::uint64_t measureNanoseconds(OperationBody&& body) {
  const auto start = std::chrono::steady_clock::now();
  body();
  const auto end = std::chrono::steady_clock::now();
  const auto elapsed =
      std::chrono::duration_cast<std::chrono::nanoseconds>(end - start);
  return static_cast<std::uint64_t>(elapsed.count());
}

void addStoragePath(const std::string& path, StorageFootprint* footprint) {
  struct stat status {};
  if (lstat(path.c_str(), &status) != 0) {
    if (errno == ENOENT) {
      return;
    }
    throw std::runtime_error("Unable to inspect " + path + ": " +
                             std::strerror(errno));
  }

  if (S_ISREG(status.st_mode)) {
    footprint->logicalBytes += static_cast<std::uint64_t>(status.st_size);
    footprint->allocatedBytes +=
        static_cast<std::uint64_t>(status.st_blocks) * 512U;
    footprint->fileCount += 1;
    return;
  }
  if (!S_ISDIR(status.st_mode)) {
    // Benchmark storage never follows symlinks or counts special files.
    return;
  }

  DIR* directory = opendir(path.c_str());
  if (directory == nullptr) {
    throw std::runtime_error("Unable to enumerate " + path + ": " +
                             std::strerror(errno));
  }

  errno = 0;
  while (dirent* entry = readdir(directory)) {
    const std::string_view name(entry->d_name);
    if (name == "." || name == "..") {
      continue;
    }
    addStoragePath(path + "/" + std::string(name), footprint);
    errno = 0;
  }
  const int enumerationError = errno;
  closedir(directory);
  if (enumerationError != 0) {
    throw std::runtime_error("Unable to enumerate " + path + ": " +
                             std::strerror(enumerationError));
  }
}

StorageFootprint measureStorageFootprint(EngineKind engine,
                                         const std::string& path) {
  StorageFootprint footprint;
  addStoragePath(path, &footprint);
  if (engine == EngineKind::sqlite) {
    addStoragePath(path + "-wal", &footprint);
    addStoragePath(path + "-shm", &footprint);
    addStoragePath(path + "-journal", &footprint);
  }
  return footprint;
}

std::uint64_t peakResidentBytes() {
  struct rusage usage {};
  if (getrusage(RUSAGE_SELF, &usage) != 0) {
    throw std::runtime_error(std::string("getrusage failed: ") +
                             std::strerror(errno));
  }
  // Darwin reports ru_maxrss in bytes. This executable is macOS-only.
  return static_cast<std::uint64_t>(usage.ru_maxrss);
}

void validateExistingStorage(const Configuration& configuration) {
  struct stat status {};
  if (lstat(configuration.path.c_str(), &status) != 0) {
    throw std::runtime_error("--reuse-existing storage not found: " +
                             configuration.path);
  }

  if (configuration.engine == EngineKind::sqlite) {
    if (!S_ISREG(status.st_mode)) {
      throw std::runtime_error(
          "--reuse-existing SQLite path is not a regular file: " +
          configuration.path);
    }
    return;
  }

  if (!S_ISDIR(status.st_mode)) {
    throw std::runtime_error(
        "--reuse-existing LevelDB path is not a directory: " +
        configuration.path);
  }
  struct stat currentStatus {};
  const std::string currentPath = configuration.path + "/CURRENT";
  if (lstat(currentPath.c_str(), &currentStatus) != 0 ||
      !S_ISREG(currentStatus.st_mode)) {
    throw std::runtime_error(
        "--reuse-existing LevelDB CURRENT file not found: " + currentPath);
  }
}

std::string engineName(EngineKind engine) {
  return engine == EngineKind::levelDB ? "leveldb" : "sqlite";
}

std::string workloadName(WorkloadKind workload) {
  switch (workload) {
    case WorkloadKind::fillSequential:
      return "fillseq";
    case WorkloadKind::fillRandom:
      return "fillrandom";
    case WorkloadKind::readRandom:
      return "readrandom";
    case WorkloadKind::overwrite:
      return "overwrite";
    case WorkloadKind::mixed:
      return "mixed";
  }
  throw std::runtime_error("Unknown workload");
}

std::string durabilityName(Durability durability) {
  return durability == Durability::strict ? "strict" : "buffered";
}

std::string jsonEscape(std::string_view value) {
  std::ostringstream escaped;
  for (const char character : value) {
    switch (character) {
      case '\\':
        escaped << "\\\\";
        break;
      case '"':
        escaped << "\\\"";
        break;
      case '\n':
        escaped << "\\n";
        break;
      case '\r':
        escaped << "\\r";
        break;
      case '\t':
        escaped << "\\t";
        break;
      default:
        if (static_cast<unsigned char>(character) < 0x20U) {
          escaped << "\\u" << std::hex << std::setw(4) << std::setfill('0')
                  << static_cast<int>(static_cast<unsigned char>(character))
                  << std::dec;
        } else {
          escaped << character;
        }
    }
  }
  return escaped.str();
}

void printUsage(std::ostream& output) {
  output
      << "Usage:\n"
      << "  native-baseline --engine leveldb|sqlite --path PATH "
         "--workload fillseq|fillrandom|readrandom|overwrite|mixed "
         "[options]\n\n"
      << "Options:\n"
      << "  --entries N                 Logical operations and key count "
         "(default: 100000)\n"
      << "  --value-size N              Bytes in each value "
         "(default: 1024)\n"
      << "  --batch-size N              Operations per measured latency "
         "sample (default: 1)\n"
      << "  --seed N                    SplitMix64 seed (default: 301)\n"
      << "  --durability buffered|strict (default: buffered)\n"
      << "  --reuse-existing            Skip warmup/reset/prefill and open an "
         "existing DB\n"
      << "  --verify-checksums true|false (default: false)\n"
      << "  --help\n\n"
      << "Without --reuse-existing, the path is disposable benchmark storage "
         "and is reset before use.\n"
      << "Reuse is valid only for readrandom, overwrite, and mixed. The "
         "existing DB must contain the canonical fillseq dataset for the "
         "same entries, value size, and seed.\n";
}

std::uint64_t parseUnsigned(const std::string& value, const char* option,
                            bool allowZero) {
  if (value.empty() || value.front() == '-') {
    throw std::runtime_error(std::string("Invalid value for ") + option +
                             ": " + value);
  }
  std::size_t parsedCharacters = 0;
  std::uint64_t result = 0;
  try {
    result = std::stoull(value, &parsedCharacters, 10);
  } catch (const std::exception&) {
    throw std::runtime_error(std::string("Invalid value for ") + option +
                             ": " + value);
  }
  if (parsedCharacters != value.size() || (!allowZero && result == 0)) {
    throw std::runtime_error(std::string("Invalid value for ") + option +
                             ": " + value);
  }
  return result;
}

Configuration parseConfiguration(int argumentCount, char** arguments) {
  Configuration configuration;

  for (int index = 1; index < argumentCount; ++index) {
    const std::string option(arguments[index]);
    if (option == "--help") {
      printUsage(std::cout);
      std::exit(0);
    }
    if (option == "--reuse-existing") {
      configuration.reuseExisting = true;
      continue;
    }
    if (index + 1 >= argumentCount) {
      throw std::runtime_error("Missing value for " + option);
    }
    const std::string value(arguments[++index]);

    if (option == "--engine") {
      if (value == "leveldb") {
        configuration.engine = EngineKind::levelDB;
      } else if (value == "sqlite") {
        configuration.engine = EngineKind::sqlite;
      } else {
        throw std::runtime_error("Invalid --engine: " + value);
      }
      configuration.hasEngine = true;
    } else if (option == "--path") {
      configuration.path = value;
    } else if (option == "--workload") {
      if (value == "fillseq") {
        configuration.workload = WorkloadKind::fillSequential;
      } else if (value == "fillrandom") {
        configuration.workload = WorkloadKind::fillRandom;
      } else if (value == "readrandom") {
        configuration.workload = WorkloadKind::readRandom;
      } else if (value == "overwrite") {
        configuration.workload = WorkloadKind::overwrite;
      } else if (value == "mixed") {
        configuration.workload = WorkloadKind::mixed;
      } else {
        throw std::runtime_error("Invalid --workload: " + value);
      }
      configuration.hasWorkload = true;
    } else if (option == "--entries") {
      const std::uint64_t parsed = parseUnsigned(value, "--entries", false);
      if (parsed > std::numeric_limits<std::size_t>::max()) {
        throw std::runtime_error("--entries exceeds size_t");
      }
      configuration.entries = static_cast<std::size_t>(parsed);
    } else if (option == "--value-size") {
      const std::uint64_t parsed =
          parseUnsigned(value, "--value-size", false);
      if (parsed > static_cast<std::uint64_t>(
                       std::numeric_limits<int>::max())) {
        throw std::runtime_error("--value-size exceeds SQLite blob limit");
      }
      configuration.valueSize = static_cast<std::size_t>(parsed);
    } else if (option == "--batch-size") {
      const std::uint64_t parsed =
          parseUnsigned(value, "--batch-size", false);
      if (parsed > std::numeric_limits<std::size_t>::max()) {
        throw std::runtime_error("--batch-size exceeds size_t");
      }
      configuration.batchSize = static_cast<std::size_t>(parsed);
    } else if (option == "--seed") {
      configuration.seed = parseUnsigned(value, "--seed", true);
    } else if (option == "--durability") {
      if (value == "buffered") {
        configuration.durability = Durability::buffered;
      } else if (value == "strict") {
        configuration.durability = Durability::strict;
      } else {
        throw std::runtime_error("Invalid --durability: " + value);
      }
    } else if (option == "--verify-checksums") {
      if (value == "true") {
        configuration.verifyChecksums = true;
      } else if (value == "false") {
        configuration.verifyChecksums = false;
      } else {
        throw std::runtime_error("Invalid --verify-checksums: " + value);
      }
    } else {
      throw std::runtime_error("Unknown option: " + option);
    }
  }

  if (!configuration.hasEngine) {
    throw std::runtime_error("--engine is required");
  }
  if (!configuration.hasWorkload) {
    throw std::runtime_error("--workload is required");
  }
  if (configuration.path.empty()) {
    throw std::runtime_error("--path is required");
  }
  if (configuration.path == "/" || configuration.path == "." ||
      configuration.path == "..") {
    throw std::runtime_error("--path must identify disposable DB storage");
  }
  if (configuration.reuseExisting &&
      !requiresPrefill(configuration.workload)) {
    throw std::runtime_error(
        "--reuse-existing is valid only for readrandom, overwrite, or mixed");
  }

  return configuration;
}

std::unique_ptr<Engine> makeEngine(const Configuration& configuration) {
  if (configuration.engine == EngineKind::levelDB) {
    return std::make_unique<LevelDBEngine>(configuration.durability,
                                           configuration.verifyChecksums);
  }
  return std::make_unique<SQLiteEngine>(configuration.durability);
}

void printResult(const Configuration& configuration, const Engine& engine,
                 const Measurement& measurement,
                 const StageMeasurements& stages,
                 const StorageFootprint& storage,
                 std::uint64_t peakRSSBytes, std::size_t operationCount) {
  std::vector<double> sortedSamples = measurement.batchMicroseconds;
  std::sort(sortedSamples.begin(), sortedSamples.end());

  const double elapsedSeconds =
      static_cast<double>(measurement.measuredNanoseconds) / 1'000'000'000.0;
  const double throughput = elapsedSeconds == 0
                                ? 0
                                : static_cast<double>(operationCount) /
                                      elapsedSeconds;
  const double operationSeconds =
      static_cast<double>(stages.operationNanoseconds) / 1'000'000'000.0;
  const double endToEndThroughput =
      operationSeconds == 0
          ? 0
          : static_cast<double>(operationCount) / operationSeconds;
  const double p50 = percentile(sortedSamples, 0.50);
  const double p95 = percentile(sortedSamples, 0.95);
  const double p99 = percentile(sortedSamples, 0.99);
  const double maximum = sortedSamples.empty() ? 0 : sortedSamples.back();

  std::ostringstream checksum;
  checksum << "0x" << std::hex << std::setw(16) << std::setfill('0')
           << measurement.checksum;

  std::ostringstream output;
  output << std::fixed;
  output << '{'
         << "\"engine\":\"" << engineName(configuration.engine) << "\","
         << "\"engine_version\":\"" << jsonEscape(engine.version())
         << "\","
         << "\"path\":\"" << jsonEscape(configuration.path) << "\","
         << "\"workload\":\"" << workloadName(configuration.workload)
         << "\","
         << "\"durability\":\"" << durabilityName(configuration.durability)
         << "\","
         << "\"entries\":" << configuration.entries << ','
         << "\"value_size\":" << configuration.valueSize << ','
         << "\"batch_size\":" << configuration.batchSize << ','
         << "\"seed\":" << configuration.seed << ','
         << "\"reuse_existing\":"
         << (configuration.reuseExisting ? "true" : "false") << ','
         << "\"verify_checksums\":"
         << (configuration.verifyChecksums ? "true" : "false") << ','
         << "\"warmup_operations\":"
         << (configuration.reuseExisting
                 ? 0
                 : std::min(configuration.entries, kWarmupOperationLimit))
         << ','
         << "\"prefill_required\":"
         << (requiresPrefill(configuration.workload) &&
                     !configuration.reuseExisting
                 ? "true"
                 : "false")
         << ','
         << "\"operations\":" << operationCount << ','
         << "\"batches\":" << sortedSamples.size() << ','
         << "\"latency_scope\":\"batch\","
         << "\"elapsed_seconds\":" << std::setprecision(9)
         << elapsedSeconds << ','
         << "\"throughput_ops_per_second\":" << std::setprecision(3)
         << throughput << ','
         << "\"end_to_end_throughput_ops_per_second\":"
         << endToEndThroughput << ','
         << "\"p50_us\":" << p50 << ','
         << "\"p95_us\":" << p95 << ','
         << "\"p99_us\":" << p99 << ','
         << "\"max_us\":" << maximum << ','
         << "\"reset_seconds\":" << std::setprecision(9)
         << static_cast<double>(stages.resetNanoseconds) / 1'000'000'000.0
         << ','
         << "\"prefill_seconds\":"
         << static_cast<double>(stages.prefillNanoseconds()) /
                1'000'000'000.0
         << ','
         << "\"prefill_open_seconds\":"
         << static_cast<double>(stages.prefillOpenNanoseconds) /
                1'000'000'000.0
         << ','
         << "\"prefill_operation_seconds\":"
         << static_cast<double>(stages.prefillOperationNanoseconds) /
                1'000'000'000.0
         << ','
         << "\"prefill_close_stable_completion_seconds\":"
         << static_cast<double>(stages.prefillCloseNanoseconds) /
                1'000'000'000.0
         << ','
         << "\"open_seconds\":"
         << static_cast<double>(stages.openNanoseconds) / 1'000'000'000.0
         << ','
         << "\"operation_seconds\":" << operationSeconds << ','
         << "\"operation_scope\":\"workload_plus_validation\","
         << "\"close_stable_completion_seconds\":"
         << static_cast<double>(stages.closeNanoseconds) / 1'000'000'000.0
         << ','
         << "\"directory_logical_bytes\":" << storage.logicalBytes << ','
         << "\"directory_allocated_bytes\":" << storage.allocatedBytes
         << ','
         << "\"storage_scope\":\"closed_database_files\","
         << "\"storage_file_count\":" << storage.fileCount << ','
         << "\"peak_rss_bytes\":" << peakRSSBytes << ','
         << "\"peak_rss_scope\":\"process_lifetime\","
         << "\"rolling_checksum\":\"" << checksum.str() << "\""
         << '}';
  std::cout << output.str() << '\n';
}

}  // namespace

int main(int argumentCount, char** arguments) {
  try {
    const Configuration configuration =
        parseConfiguration(argumentCount, arguments);
    const Dataset dataset(configuration.entries, configuration.valueSize,
                          configuration.seed);
    const std::vector<Operation> operations = makeOperations(
        configuration.workload, configuration.entries, configuration.entries,
        configuration.seed);

    if (configuration.reuseExisting) {
      validateExistingStorage(configuration);
    } else {
      std::unique_ptr<Engine> warmupEngine = makeEngine(configuration);
      runWarmup(warmupEngine.get(), configuration);
    }

    StageMeasurements stages;
    if (requiresPrefill(configuration.workload) &&
        !configuration.reuseExisting) {
      std::unique_ptr<Engine> setupEngine = makeEngine(configuration);
      stages.resetNanoseconds = measureNanoseconds(
          [&] { setupEngine->destroyStorage(configuration.path); });
      stages.prefillOpenNanoseconds = measureNanoseconds(
          [&] { setupEngine->open(configuration.path, false); });
      stages.prefillOperationNanoseconds = measureNanoseconds(
          [&] { prefill(setupEngine.get(), dataset, configuration.batchSize); });
      stages.prefillCloseNanoseconds =
          measureNanoseconds([&] { setupEngine->close(); });
    }

    std::unique_ptr<Engine> engine = makeEngine(configuration);
    if (!requiresPrefill(configuration.workload)) {
      stages.resetNanoseconds = measureNanoseconds(
          [&] { engine->destroyStorage(configuration.path); });
    }
    stages.openNanoseconds = measureNanoseconds(
        [&] { engine->open(configuration.path, false); });

    Measurement measurement;
    stages.operationNanoseconds = measureNanoseconds([&] {
      measurement = executeOperations(
          engine.get(), dataset, operations, configuration.batchSize,
          requiresPrefill(configuration.workload), true);
    });
    stages.closeNanoseconds = measureNanoseconds([&] { engine->close(); });

    const StorageFootprint storage =
        measureStorageFootprint(configuration.engine, configuration.path);
    const std::uint64_t peakRSSBytes = peakResidentBytes();
    printResult(configuration, *engine, measurement, stages, storage,
                peakRSSBytes, operations.size());
    return 0;
  } catch (const std::exception& error) {
    std::cerr << "native-baseline: " << error.what() << '\n';
    return 1;
  }
}
