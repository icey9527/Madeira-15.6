#include "d3d11_multithread.hpp"
#include "thread.hpp"
#include "util_bit.hpp"
#include "util_likely.hpp"
#include <atomic>

namespace dxmt {

void d3d11_device_mutex::lock() {
  if (!protected_)
    return;
  uint32_t tid = dxmt::this_thread::get_id();
  uint32_t expected = 0;
  while(!owner_.compare_exchange_weak(expected, tid, std::memory_order_acquire)) {
    if (unlikely(expected == tid))
      break;
    // better to spin here
    while (owner_.load(std::memory_order_relaxed)) {
#if defined(DXMT_ARCH_X86)
      _mm_pause();
#elif defined(DXMT_ARCH_ARM64)
      __asm__ __volatile__("yield");
#else
// do nothing
#endif
    }
    expected = 0;
  }
  counter_++;
}
void d3d11_device_mutex::unlock() noexcept {
  if (!protected_)
    return;
  /* Upstream 64751858 (0062-dxmt-mt-unlock-owner): another thread may turn
   * protection on between this thread's lock() and unlock(), leaving counter_
   * at 0 so decrementing wraps to 0xffffffff and deadlocks future locks. */
  if (unlikely(owner_.load(std::memory_order_relaxed) != dxmt::this_thread::get_id()))
    return;
  counter_--;
  if (likely(counter_ == 0))
    owner_.store(0, std::memory_order_release);
}

bool d3d11_device_mutex::set_protected(bool Protected) {
  bool ret = protected_;
  protected_ = Protected;
  if (ret && !Protected) {
    counter_ = 0;
    owner_.store(0, std::memory_order_release);
  }
  return ret;
}
bool d3d11_device_mutex::get_protected() { return protected_; }

}; // namespace dxmt