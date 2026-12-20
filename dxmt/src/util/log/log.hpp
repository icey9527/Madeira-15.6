/*
 * This file is part of DXMT, Copyright (c) 2023 Feifan He
 *
 * Derived from a part of DXVK (originally under zlib License),
 * Copyright (c) 2017 Philip Rebohle
 * Copyright (c) 2019 Joshua Ashton
 *
 * See <https://github.com/doitsujin/dxvk/blob/master/LICENSE>
 */

#pragma once

#include <cstdint>
#include <fstream>
#include <string>
#include <utility>

#include "../thread.hpp"
#include "../util_string.hpp"

namespace dxmt {

enum class LogLevel : uint32_t {
  Trace = 0,
  Debug = 1,
  Info = 2,
  Warn = 3,
  Error = 4,
  None = 5,
};

using PFN_wineLogOutput = int(__cdecl *)(const char *);

/**
 * \brief Logger
 *
 * Logger for one DLL. Creates a text file and
 * writes all log messages to that file.
 *
 * MADEIRA: emitMsg only formats and enqueues; a worker thread owns the
 * sinks (__wine_dbg_output / stderr / the log file) and writes in
 * batches, flushing only once the queue drains. The old path took a
 * mutex and made a synchronous write to the O_APPEND log file on the
 * calling (game) thread for every line -- PAL4 alone emitted ~1.5
 * warn lines per frame, on top of Wine's own debug output. The queue
 * is bounded (see log.cpp): if the sink ever falls that far behind,
 * new chunks are dropped and counted rather than stalling the game,
 * and the worker reports the drop count once it catches up. Error
 * lines wait for their chunk to drain so a crash right after an
 * error does not lose it. If the worker cannot start, logging falls
 * back to the old synchronous path.
 */
class Logger {

public:
  Logger(const std::string &file_name);
  ~Logger();

  static void trace(const std::string &message);
  static void debug(const std::string &message);
  static void info(const std::string &message);
  static void warn(const std::string &message);
  static void err(const std::string &message);
  static void log(LogLevel level, const std::string &message);

  static LogLevel logLevel() { return s_instance.m_minLevel; }

  /* MADEIRA: lets the macros below skip str::format entirely for a
   * disabled level instead of formatting and then discarding. */
  static bool enabled(LogLevel level) {
    return level >= s_instance.m_minLevel;
  }

private:
  static Logger s_instance;

  /* The queue, sinks and worker live in a heap Impl that is
   * deliberately leaked (see log.cpp): the worker is detached, so
   * nothing it touches may be destroyed by static teardown. */
  struct Impl;
  Impl *m_impl;

  const LogLevel m_minLevel;
  const std::string m_fileName;

  void emitMsg(LogLevel level, const std::string &message);

  std::string getFileName(const std::string &base);

  static LogLevel getMinLogLevel();
};

} // namespace dxmt


#define TRACE(...)                                                             \
  do {                                                                         \
    if (Logger::enabled(LogLevel::Trace))                                      \
      Logger::trace(str::format(__VA_ARGS__));                                 \
  } while (0)

#define DEBUG(...)                                                             \
  do {                                                                         \
    if (Logger::enabled(LogLevel::Debug))                                      \
      Logger::debug(str::format(__VA_ARGS__));                                 \
  } while (0)

#define WARN(...)                                                              \
  do {                                                                         \
    if (Logger::enabled(LogLevel::Warn))                                       \
      Logger::warn(str::format(__VA_ARGS__));                                  \
  } while (0)

#define ERR(...)                                                               \
  do {                                                                         \
    if (Logger::enabled(LogLevel::Error))                                      \
      Logger::err(str::format(__VA_ARGS__));                                   \
  } while (0)

#define ERR_ONCE(...)                                                          \
  do {                                                                         \
    static bool s_errorShown = false;                                          \
    if (Logger::enabled(LogLevel::Error) &&                                    \
        !std::exchange(s_errorShown, true)) {                                  \
      Logger::err(str::format(__VA_ARGS__));                                   \
    }                                                                          \
  } while (0)
