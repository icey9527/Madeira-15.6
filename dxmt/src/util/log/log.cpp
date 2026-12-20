/*
 * This file is part of DXMT, Copyright (c) 2023 Feifan He
 *
 * Derived from a part of DXVK (originally under zlib License),
 * Copyright (c) 2017 Philip Rebohle
 * Copyright (c) 2019 Joshua Ashton
 *
 * See <https://github.com/doitsujin/dxvk/blob/master/LICENSE>
 */

#include <array>
#include <atomic>
#include <cstdio>
#include <deque>
#include <fstream>
#include <utility>
#include <vector>

#include "log.hpp"

#include "../thread.hpp"
#include "../util_env.hpp"
#include "util_string.hpp"

namespace dxmt {

namespace {

/* MADEIRA: queue bounds. At PAL4's ~1.5 warn lines/frame (~600 B
 * each) and 60 fps the producer makes ~55 KB/s, which the worker
 * drains in one batch per wakeup; 4 MiB is over a minute of slack.
 * The bound exists so a wedged sink drops log chunks (counted, and
 * reported by the worker) instead of growing memory or stalling the
 * game thread. */
constexpr size_t kMaxQueuedChunks = 8192;
constexpr size_t kMaxQueuedBytes = 4u << 20;
constexpr size_t kBatchChunks = 128;
constexpr size_t kBatchBytes = 64u << 10;

/* The thread currently inside a sink write, 0 when none. A sink
 * that logs back into DXMT (Wine debug output can) must enqueue,
 * never take the sink mutex again or wait for itself to drain.
 * An atomic id instead of thread_local: PE TLS in a Wine DLL is a
 * needless risk for a recursion guard. */
std::atomic<uint32_t> g_sinkThreadId{0};

#ifdef _WIN32
/* Address anchor for pinning this module (see emitMsg). */
void logModuleAnchor() {}
#endif

bool inSink() {
  return g_sinkThreadId.load(std::memory_order_relaxed) ==
         dxmt::this_thread::get_id();
}

} // namespace

struct Logger::Impl {
  /* Guards the queue and every field below except the sinks, which
   * m_sinkMutex serialises (worker batch vs. synchronous fallback). */
  dxmt::mutex m_mutex;
  dxmt::condition_variable m_cv;
  dxmt::mutex m_sinkMutex;

  std::deque<std::pair<uint64_t, std::string>> m_queue;
  size_t m_queueBytes = 0;
  uint64_t m_nextSeq = 1;
  uint64_t m_drainedSeq = 0;
  uint64_t m_dropped = 0;

  bool m_initialized = false;
  bool m_workerStarted = false;
  bool m_syncFallback = false;
  PFN_wineLogOutput m_wineLogOutput = nullptr;

  std::ofstream m_fileStream;
  /* ml752: set only when a file log is actually opened. `if (m_fileStream)`
   * evaluates std::ofstream's operator bool, and ofstream VIRTUALLY inherits
   * basic_ios -- so that load reads a vbase offset from the vtable at a
   * NEGATIVE offset. With a null vtable it faults at exactly -24, which is the
   * crash that replaced the real "failed to create D3D11 device" message on a
   * virtual Metal device. A plain bool cannot fault. */
  bool m_fileStreamOpen = false;
  /* Backing store for the stream buffer, sized so a batch lands in
   * one write; flushed by the worker only once the queue drains. */
  std::vector<char> m_fileBuffer = std::vector<char>(kBatchBytes);

  /* One chunk = one message, every line already prefixed and
   * newline-terminated. Caller holds m_sinkMutex. */
  void writeChunk(const std::string &chunk) {
    g_sinkThreadId.store(dxmt::this_thread::get_id(),
                         std::memory_order_relaxed);
    if (m_wineLogOutput)
      m_wineLogOutput(chunk.c_str());
    else
      std::fwrite(chunk.data(), 1, chunk.size(), stderr);

    /* ml752: guard on the bool, NOT on the stream -- see above. */
    if (m_fileStreamOpen)
      m_fileStream.write(chunk.data(), static_cast<std::streamsize>(chunk.size()));
    g_sinkThreadId.store(0, std::memory_order_relaxed);
  }

  /* Caller holds m_sinkMutex. No fsync anywhere: the log file is a
   * diagnostic, and durability against power loss is not worth a
   * per-batch sync on flash. */
  void flushSinks() {
    if (!m_wineLogOutput)
      std::fflush(stderr);
    if (m_fileStreamOpen)
      m_fileStream.flush();
  }

  void workerLoop() {
    std::vector<std::pair<uint64_t, std::string>> batch;
    for (;;) {
      uint64_t dropped = 0;
      {
        std::unique_lock<dxmt::mutex> lock(m_mutex);
        m_cv.wait(lock, [this] { return !m_queue.empty(); });

        batch.clear();
        size_t bytes = 0;
        while (!m_queue.empty() && batch.size() < kBatchChunks &&
               (batch.empty() || bytes < kBatchBytes)) {
          bytes += m_queue.front().second.size();
          m_queueBytes -= m_queue.front().second.size();
          batch.push_back(std::move(m_queue.front()));
          m_queue.pop_front();
        }
        if (m_queue.empty() && m_dropped != 0) {
          dropped = m_dropped;
          m_dropped = 0;
        }
      }

      try {
        std::lock_guard<dxmt::mutex> sinkLock(m_sinkMutex);
        for (const auto &chunk : batch)
          writeChunk(chunk.second);
        if (dropped != 0) {
          writeChunk(str::format("warn:  [log] dropped ", dropped,
                                 " chunk(s), queue was full\n"));
        }
        /* Flush only once caught up: under load this is one flush
         * per drain instead of one per line, and a pulled log still
         * ends at the last line once the game goes quiet. */
        bool idle;
        {
          std::lock_guard<dxmt::mutex> lock(m_mutex);
          idle = m_queue.empty();
        }
        if (idle)
          flushSinks();
      } catch (...) {
        /* A sink failure must not kill the worker and strand every
         * later chunk (error lines wait for their drain). */
        g_sinkThreadId.store(0, std::memory_order_relaxed);
      }

      {
        std::lock_guard<dxmt::mutex> lock(m_mutex);
        if (!batch.empty())
          m_drainedSeq = batch.back().first;
      }
      m_cv.notify_all();
    }
  }
};

Logger::Logger(const std::string &fileName)
    : m_impl(new Impl()), m_minLevel(getMinLogLevel()), m_fileName(fileName) {}

/* m_impl is deliberately leaked: the detached worker may still be
 * writing while statics tear down, and everything it touches (queue,
 * sinks, mutexes) must outlive that. One small allocation per DLL. */
Logger::~Logger() {}

void Logger::trace(const std::string &message) {
  s_instance.emitMsg(LogLevel::Trace, message);
}

void Logger::debug(const std::string &message) {
  s_instance.emitMsg(LogLevel::Debug, message);
}

void Logger::info(const std::string &message) {
  s_instance.emitMsg(LogLevel::Info, message);
}

void Logger::warn(const std::string &message) {
  s_instance.emitMsg(LogLevel::Warn, message);
}

void Logger::err(const std::string &message) {
  s_instance.emitMsg(LogLevel::Error, message);
}

void Logger::log(LogLevel level, const std::string &message) {
  s_instance.emitMsg(level, message);
}

void Logger::emitMsg(LogLevel level, const std::string &message) {
  if (level < m_minLevel || message.empty())
    return;

  static const char *s_prefixes[5] = {"trace: ", "debug: ", "info:  ",
                                      "warn:  ", "err:   "};
  const char *prefix = s_prefixes[static_cast<uint32_t>(level)];

  /* Prefix every line into one chunk. The old path built two
   * stringstreams per line under the sink mutex; this is one
   * allocation, done before any lock is taken. */
  std::string chunk;
  chunk.reserve(message.size() + 16);
  size_t pos = 0;
  while (pos < message.size()) {
    size_t eol = message.find('\n', pos);
    if (eol == std::string::npos)
      eol = message.size();
    chunk += prefix;
    chunk.append(message, pos, eol - pos);
    chunk += '\n';
    pos = eol + 1;
  }

  Impl &impl = *m_impl;
  uint64_t seq = 0;
  bool queued = false;
  {
    std::lock_guard<dxmt::mutex> lock(impl.m_mutex);

    if (!std::exchange(impl.m_initialized, true)) {
#ifdef _WIN32
      HMODULE ntdll = GetModuleHandleA("ntdll.dll");

      if (ntdll)
        impl.m_wineLogOutput = reinterpret_cast<PFN_wineLogOutput>(
            GetProcAddress(ntdll, "__wine_dbg_output"));
#endif
      auto path = getFileName(m_fileName);

      if (!path.empty()) {
        impl.m_fileStream.rdbuf()->pubsetbuf(impl.m_fileBuffer.data(),
                                             static_cast<std::streamsize>(
                                                 impl.m_fileBuffer.size()));
        impl.m_fileStream.open(str::topath(path.c_str()).c_str());
        impl.m_fileStreamOpen = true; /* ml752 */
      }
    }

    if (!impl.m_workerStarted && !impl.m_syncFallback) {
      /* The worker is detached and runs this DLL's code for the
       * rest of the process, so the module must never unload under
       * it. Pin it; if that fails, stay synchronous. */
      bool pinned = true;
#ifdef _WIN32
      HMODULE self = nullptr;
      pinned = GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_PIN |
                                      GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                                  reinterpret_cast<LPCSTR>(&logModuleAnchor),
                                  &self) != FALSE;
#endif
      if (pinned) {
        try {
          dxmt::thread worker([&impl] { impl.workerLoop(); });
          worker.detach();
          impl.m_workerStarted = true;
        } catch (...) {
          impl.m_syncFallback = true;
        }
      } else {
        impl.m_syncFallback = true;
      }
    }

    if (impl.m_workerStarted) {
      if (impl.m_queue.size() < kMaxQueuedChunks &&
          impl.m_queueBytes + chunk.size() <= kMaxQueuedBytes) {
        seq = impl.m_nextSeq++;
        impl.m_queueBytes += chunk.size();
        impl.m_queue.emplace_back(seq, std::move(chunk));
        queued = true;
      } else if (level < LogLevel::Error || inSink()) {
        ++impl.m_dropped;
        return;
      }
      /* An error chunk that does not fit falls through to the
       * synchronous write below: out of order against the queued
       * chunks, but an error is the one line that must not drop. */
    }
  }

  if (!queued) {
    if (inSink())
      return; /* sink logging back into itself, synchronous path */
    std::lock_guard<dxmt::mutex> sinkLock(impl.m_sinkMutex);
    impl.writeChunk(chunk);
    if (level >= LogLevel::Error)
      impl.flushSinks();
    return;
  }

  impl.m_cv.notify_one();

  /* Errors drain before returning, so the line is in the file even
   * if the process dies right after logging it. Rare enough that
   * the wait costs nothing measurable; never wait from the worker
   * itself (inSink()), which would deadlock on its own drain. */
  if (level >= LogLevel::Error && !inSink()) {
    std::unique_lock<dxmt::mutex> lock(impl.m_mutex);
    impl.m_cv.wait(lock, [&impl, seq] { return impl.m_drainedSeq >= seq; });
  }
}

std::string Logger::getFileName(const std::string &base) {
  std::string path = env::getEnvVar("DXMT_LOG_PATH");

  if (path == "none")
    return std::string();

  // Don't create a log file if we're writing to wine's console output
  if (path.empty() && m_impl->m_wineLogOutput)
    return std::string();

  if (!path.empty() && *path.rbegin() != '/')
    path += '/';

  std::string exeName = env::getExeBaseName();
  path += exeName + "_" + base;
  return path;
}

LogLevel Logger::getMinLogLevel() {
  const std::array<std::pair<const char *, LogLevel>, 6> logLevels = {{
      {"trace", LogLevel::Trace},
      {"debug", LogLevel::Debug},
      {"info", LogLevel::Info},
      {"warn", LogLevel::Warn},
      {"error", LogLevel::Error},
      {"none", LogLevel::None},
  }};

  const std::string logLevelStr = env::getEnvVar("DXMT_LOG_LEVEL");

  for (const auto &pair : logLevels) {
    if (logLevelStr == pair.first)
      return pair.second;
  }

  return LogLevel::Info;
}

} // namespace dxmt
