#include "d3d11_query.hpp"
#include "dxmt_occlusion_query.hpp"

namespace dxmt {

class OcculusionQuery : public MTLD3DQueryBase<IMTLD3DOcclusionQuery> {
  using MTLD3DQueryBase<IMTLD3DOcclusionQuery>::MTLD3DQueryBase;

  QueryState state = QueryState::Signaled;

  Rc<VisibilityResultQuery> query = new VisibilityResultQuery();
  uint64_t accumulated_value = 0;
  uint64_t target_chunk_seq_id = 0;
  uint32_t poll_burst = 0;
  uint64_t last_pending_poll_ns = 0;

  virtual UINT STDMETHODCALLTYPE
  GetDataSize() override {
    return desc_.Query == D3D11_QUERY_OCCLUSION_PREDICATE ? sizeof(BOOL) : sizeof(UINT64);
  };

  virtual HRESULT
  GetData(void *data) override {
    if (state == QueryState::Building) {
      return DXGI_ERROR_INVALID_CALL;
    }
    if (state == QueryState::Signaled || query->getValue(&accumulated_value)) {
      if (desc_.Query == D3D11_QUERY_OCCLUSION_PREDICATE) {
        *((BOOL *)data) = accumulated_value != 0;
      } else {
        *((uint64_t *)data) = accumulated_value;
      }
      query = new VisibilityResultQuery();
      state = QueryState::Signaled;
      target_chunk_seq_id = 0;
      poll_burst = 0;
      last_pending_poll_ns = 0;
      return S_OK;
    }
    return S_FALSE;
  }

  virtual bool
  Begin() override {
    if (state == QueryState::Signaled) {
      state = QueryState::Building;
      target_chunk_seq_id = 0;
      poll_burst = 0;
      last_pending_poll_ns = 0;
      return true;
    }
    if (state == QueryState::Issued) {
      // discard previous issued query
      state = QueryState::Building;
      query = new VisibilityResultQuery();
      target_chunk_seq_id = 0;
      poll_burst = 0;
      last_pending_poll_ns = 0;
      return true;
    }
    // FIXME: it's effectively ignoring  Begin() after Begin()
    return false;
  };

  virtual bool
  End(uint64_t chunk_seq_id = 0) override {
    if (state == QueryState::Signaled) {
      // ignore  a single End()
      accumulated_value = 0;
      return false;
    }
    if (state == QueryState::Issued) {
      // FIXME: it's effectively ignoring End() after End()
      return false;
    }
    state = QueryState::Issued;
    target_chunk_seq_id = chunk_seq_id;
    poll_burst = 0;
    last_pending_poll_ns = 0;
    return true;
  };

  virtual void DoDeferredQuery(dxmt::Rc<dxmt::VisibilityResultQuery> &deferred_query, uint64_t chunk_seq_id = 0) override{
    accumulated_value = 0;
    state = QueryState::Issued;
    query = deferred_query;
    target_chunk_seq_id = chunk_seq_id;
    poll_burst = 0;
    last_pending_poll_ns = 0;
  };

  virtual uint64_t TargetChunkSeqId() const override {
    return target_chunk_seq_id;
  }

  virtual uint32_t RecordPendingPoll(uint64_t now_ns) override {
    poll_burst = last_pending_poll_ns && now_ns >= last_pending_poll_ns &&
                         now_ns - last_pending_poll_ns <= kEventPollBurstGapNanos
                     ? std::min(poll_burst + 1, kEventPollsBeforePark + 1)
                     : 1;
    last_pending_poll_ns = now_ns;
    return poll_burst;
  }

  virtual void NoteParkReturn(uint64_t now_ns) override {
    last_pending_poll_ns = now_ns;
  }

  virtual Rc<VisibilityResultQuery> __query() override {
    return query;
  }
};

HRESULT
CreateOcculusionQuery(MTLD3D11Device *pDevice, const D3D11_QUERY_DESC *pDesc, ID3D11Query **ppQuery) {
  if (ppQuery) {
    *ppQuery = ref(new OcculusionQuery(pDevice, pDesc));
    return S_OK;
  }
  return S_FALSE;
}

} // namespace dxmt