#!/usr/bin/env python3
"""Exercise the actual patched NPU RX entry processor with host ownership stubs.

Usage: python3 scripts/tests/test-mt76-npu-rx.py /path/to/patched/mt76
Run package/kernel/mt76/prepare first. Requires a host C compiler.
This checks software queue/page ownership, not DMA ordering on real hardware.
"""
import pathlib
import subprocess
import sys
import tempfile


STUBS = r'''
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef uint32_t u32;
#define SLOTS 32
#define NPU_RX_DMA_DESC_DONE_MASK (1U << 31)
#define NPU_RX_DMA_DESC_CUR_LEN_MASK 0xffffU
#define NPU_RX_DMA_PKT_COUNT_MASK 0xffU
#define FIELD_GET(mask, value) (((value) & (mask)) >> __builtin_ctz(mask))
#define READ_ONCE(value) (value)
#define unlikely(value) (value)
#define max_t(type, a, b) ((type)(a) > (type)(b) ? (type)(a) : (type)(b))
#define ARRAY_SIZE(array) (sizeof(array) / sizeof((array)[0]))

struct page { char data[2048]; unsigned int returned; };
struct skb_shared_info { int nr_frags; struct page *frags[MAX_SKB_FRAGS]; };
struct sk_buff { struct page *head; unsigned int len; struct skb_shared_info sh; };
struct airoha_npu_rx_dma_desc { u32 ctrl, info; };
struct mt76_queue_entry { char *buf; uintptr_t dma_addr[1]; int dma_len[1]; };
struct mt76_queue {
    struct airoha_npu_rx_dma_desc *desc;
    struct mt76_queue_entry *entry;
    int tail, queued, ndesc, buf_size, pending;
    void *page_pool;
    struct sk_buff *rx_head;
};
struct net_device { int unused; };
struct napi_struct { struct net_device *dev; };
enum mt76_rxq_id { MT_RXQ_MAIN = 0 };
struct mt76_dev;
struct mt76_driver_ops {
    void (*rx_skb)(struct mt76_dev *dev, enum mt76_rxq_id qid,
                   struct sk_buff *skb, u32 *info);
};
struct mt76_dev {
    void *dma_dev;
    struct napi_struct napi[1];
    struct mt76_queue q_rx[1];
    const struct mt76_driver_ops *drv;
};
static struct page pages[SLOTS];
static struct airoha_npu_rx_dma_desc descriptors[SLOTS];
static struct mt76_queue_entry entries[SLOTS];
static struct sk_buff packet;
static struct sk_buff *delivered_skb;
static u32 delivered_info;
static int returned, synced, barriers, poll_completed;
static bool fail_alloc;

static struct mt76_dev *mt76_priv(struct net_device *ndev)
{
    return (struct mt76_dev *)ndev;
}
static void dma_rmb(void) { barriers++; }
static int page_pool_get_dma_dir(void *pool) { (void)pool; return 0; }
static void dma_sync_single_for_cpu(void *dev, uintptr_t addr, int len, int dir)
{ (void)dev; (void)addr; (void)len; (void)dir; synced++; }
static struct page *virt_to_head_page(void *buf) { return (struct page *)buf; }
static char *page_address(struct page *page) { return page->data; }
static void mt76_put_page_pool_buf(void *buf, bool direct)
{
    struct page *page = buf;
    (void)direct;
    assert(page >= pages && page < pages + SLOTS);
    assert(page->returned++ == 0);
    returned++;
}
static struct sk_buff *napi_build_skb(void *buf, int size)
{
    (void)size;
    if (fail_alloc) return NULL;
    memset(&packet, 0, sizeof(packet));
    packet.head = buf;
    return &packet;
}
static void dev_kfree_skb(struct sk_buff *skb)
{
    if (!skb) return;
    if (skb->head)
        mt76_put_page_pool_buf(skb->head, false);
    for (int i = 0; i < skb->sh.nr_frags; i++)
        mt76_put_page_pool_buf(skb->sh.frags[i], false);
    memset(skb, 0, sizeof(*skb));
}
static void __skb_put(struct sk_buff *skb, int len) { skb->len += len; }
static void skb_reset_mac_header(struct sk_buff *skb) { (void)skb; }
static void skb_mark_for_recycle(struct sk_buff *skb) { (void)skb; }
static struct skb_shared_info *skb_shinfo(struct sk_buff *skb) { return &skb->sh; }
static void skb_add_rx_frag(struct sk_buff *skb, int n, struct page *page,
                           long offset, int len, int size)
{
    assert(n >= 0 && n < MAX_SKB_FRAGS && offset == 0);
    (void)size;
    skb->sh.frags[n] = page;
    skb->sh.nr_frags++;
    skb->len += len;
}
static void test_rx_skb(struct mt76_dev *dev, enum mt76_rxq_id qid,
                        struct sk_buff *skb, u32 *info)
{
    (void)dev;
    assert(qid == MT_RXQ_MAIN);
    assert(!delivered_skb);
    delivered_skb = skb;
    delivered_info = *info;
}
static void mt76_rx_poll_complete(struct mt76_dev *dev, enum mt76_rxq_id qid,
                                  struct napi_struct *napi)
{
    (void)dev; (void)qid; (void)napi;
    poll_completed++;
}
static const struct mt76_driver_ops test_drv_ops = {
    .rx_skb = test_rx_skb,
};
'''

CASES = r'''
static void setup_dev(struct mt76_dev *dev, int tail, int count)
{
    memset(pages, 0, sizeof(pages));
    memset(&packet, 0, sizeof(packet));
    memset(dev, 0, sizeof(*dev));
    delivered_skb = NULL;
    delivered_info = 0;
    returned = synced = barriers = poll_completed = 0;
    fail_alloc = false;
    for (int i = 0; i < SLOTS; i++) {
        entries[i] = (struct mt76_queue_entry){
            .buf = pages[i].data, .dma_addr = { (uintptr_t)&pages[i] },
            .dma_len = { 1800 }
        };
        descriptors[i] = (struct airoha_npu_rx_dma_desc){
            .ctrl = NPU_RX_DMA_DESC_DONE_MASK | 64, .info = 0x1000U + i
        };
    }
    descriptors[tail].info = count;
    dev->drv = &test_drv_ops;
    dev->napi[0].dev = (struct net_device *)dev;
    dev->q_rx[0] = (struct mt76_queue){
        .desc = descriptors, .entry = entries, .tail = tail,
        .queued = SLOTS - 1, .ndesc = SLOTS, .buf_size = 2048
    };
}

int main(void)
{
    struct mt76_dev dev;
    unsigned int cases = 0;
    for (int tail = 0; tail < SLOTS; tail++) {
        for (int count = 0; count <= SLOTS; count++) {
            int frames = count ? count : 1;
            for (int oom = 0; oom < 2; oom++) {
                setup_dev(&dev, tail, count);
                fail_alloc = oom;
                int ret = mt76_npu_rx_process_entry(&dev.napi[0]);
                struct mt76_queue *q = &dev.q_rx[0];
                if (frames >= SLOTS) {
                    assert(ret == -EBUSY);
                    assert(q->tail == (tail + SLOTS - 1) % SLOTS);
                    assert(q->queued == 0 && q->pending == 1);
                    assert(synced == SLOTS - 1);
                    assert(!delivered_skb && !poll_completed);
                } else {
                    bool dropped = oom || frames > MAX_SKB_FRAGS + 1;
                    assert(ret == 0);
                    assert(q->tail == (tail + frames) % SLOTS);
                    assert(q->queued == SLOTS - 1 - frames);
                    assert(q->pending == 0 && !q->rx_head);
                    assert(synced == frames);
                    for (int i = 0; i < frames; i++)
                        assert(!q->entry[(tail + i) % SLOTS].buf);
                    if (dropped) {
                        assert(!delivered_skb && !poll_completed);
                        assert(returned == frames);
                    } else {
                        assert(delivered_skb == &packet && poll_completed == 1);
                        assert(!returned);
                        assert(delivered_skb->len == (unsigned int)frames * 64);
                        assert(delivered_skb->sh.nr_frags == frames - 1);
                        assert(delivered_skb->head == &pages[tail]);
                        for (int i = 1; i < frames; i++)
                            assert(delivered_skb->sh.frags[i - 1] ==
                                   &pages[(tail + i) % SLOTS]);
                        assert(delivered_info ==
                               descriptors[(tail + frames - 1) % SLOTS].info);
                    }
                }
                cases++;
            }
        }
        for (int mode = 0; mode < 4; mode++) {
            setup_dev(&dev, tail, 3);
            struct mt76_queue *q = &dev.q_rx[0];
            if (mode == 0) q->queued = 0;
            if (mode == 1) descriptors[tail].ctrl = 64;
            if (mode == 2) descriptors[(tail + 2) % SLOTS].ctrl = 64;
            if (mode == 3) q->queued = 2;
            int queued = q->queued;
            assert(mt76_npu_rx_process_entry(&dev.napi[0]) == -EBUSY);
            assert(!delivered_skb && !poll_completed && !returned);
            if (mode < 2) {
                assert(q->tail == tail && q->queued == queued);
                assert(!synced && !barriers);
            } else {
                assert(q->tail == (tail + 2) % SLOTS);
                assert(q->queued == queued - 2 && q->pending == 1);
                assert(synced == 2 && q->rx_head == &packet);
                if (mode == 2) {
                    descriptors[(tail + 2) % SLOTS].ctrl =
                        NPU_RX_DMA_DESC_DONE_MASK | 64;
                    assert(mt76_npu_rx_process_entry(&dev.napi[0]) == 0);
                    assert(delivered_skb == &packet && poll_completed == 1);
                    assert(delivered_skb->sh.nr_frags == 2 && q->pending == 0);
                }
            }
            cases++;
        }
    }
    printf("NPU RX: %u ownership/wrap/OOM/resume cases passed (MAX_SKB_FRAGS=%d)\n",
           cases, MAX_SKB_FRAGS);
}
'''


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    source = (pathlib.Path(sys.argv[1]) / 'npu.c').read_text()
    start = source.index('static int mt76_npu_rx_process_entry(')
    end = source.index('\nvoid mt76_npu_rx_info(', start)
    with tempfile.TemporaryDirectory(prefix='mt76-npu-rx-') as directory:
        work = pathlib.Path(directory)
        harness = work / 'rx.c'
        harness.write_text(STUBS + source[start:end] + CASES)
        for fragments in (2, 17):
            binary = work / f'rx-{fragments}'
            subprocess.run([
                'cc', '-std=gnu11', '-Wall', '-Wextra', '-Werror',
                '-Wno-sign-compare', '-Wno-unused-function',
                '-fsanitize=address,undefined',
                f'-DMAX_SKB_FRAGS={fragments}', str(harness), '-o', str(binary)
            ], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    main()
