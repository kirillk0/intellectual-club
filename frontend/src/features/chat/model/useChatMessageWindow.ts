import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch, type Ref } from 'vue';
import type { ChatBranchMessage } from '@/types/api';

const PAGE_SIZE = 6;

// Keep the full branch for search, actions and navigation. Scrolling grows
// the window in place; only an explicit jump can discard mounted messages.
export function useChatMessageWindow(branch: Ref<ChatBranchMessage[]>, active: Ref<boolean>) {
  const first = ref(0);
  // An open end follows new replies; a finite end stays put while reading history.
  const limit = ref<number | null>(null);
  const printing = ref(false);
  const marker = ref<HTMLElement | null>(null);
  const laterMarker = ref<HTMLElement | null>(null);
  const start = computed(() => printing.value ? 0 : first.value);
  const end = computed(() => printing.value ? branch.value.length : limit.value ?? branch.value.length);
  const remaining = computed(() => branch.value.length - end.value);
  const messages = computed(() => branch.value.slice(start.value, end.value).map((msg, offset) => ({
    msg, idx: start.value + offset,
  })));

  const setEnd = (index: number) => {
    limit.value = index < branch.value.length ? index : null;
  };

  const reset = () => {
    limit.value = null;
    first.value = Math.max(0, branch.value.length - PAGE_SIZE);
  };
  watch(() => branch.value.length, (length) => {
    if (limit.value !== null && limit.value >= length) limit.value = null;
    first.value = Math.min(first.value, Math.max(0, length - PAGE_SIZE));
  });

  const reveal = (id: number) => {
    const index = branch.value.findIndex((message) => message.id === id);
    if (index < 0 || (index >= start.value && index < end.value)) return;
    if (index < start.value - PAGE_SIZE || index >= end.value + PAGE_SIZE) {
      // Mount one page around a distant target, not the entire gap to the old window.
      const lastPage = Math.max(0, branch.value.length - PAGE_SIZE);
      first.value = Math.min(lastPage, Math.max(0, index - Math.floor(PAGE_SIZE / 2)));
      setEnd(first.value + PAGE_SIZE);
    } else if (index < start.value) {
      first.value = index;
    } else {
      setEnd(index + 1);
    }
  };

  const setMarker = (el: unknown) => {
    marker.value = el instanceof HTMLElement ? el : null;
  };

  const setLaterMarker = (el: unknown) => {
    laterMarker.value = el instanceof HTMLElement ? el : null;
  };

  const showLater = () => {
    if (active.value && remaining.value) setEnd(end.value + PAGE_SIZE);
  };

  const showEarlier = async () => {
    const anchor = marker.value?.nextElementSibling;
    if (!anchor?.isConnected || !start.value || !active.value) return;
    const top = anchor.getBoundingClientRect().top;
    first.value = Math.max(0, first.value - PAGE_SIZE);
    await nextTick();
    if (!anchor.isConnected || !active.value) return;
    // Measure the remaining displacement, not scrollHeight: some browsers
    // already anchor the viewport and a reply may be growing below us.
    const delta = anchor.getBoundingClientRect().top - top;
    if (delta) window.scrollBy(0, delta);
  };

  const observeEdge = (
    edge: Ref<HTMLElement | null>, hidden: Ref<number>, show: () => void, rootMargin: string
  ) => {
    watch([edge, hidden, active], ([button, count, enabled], _, onCleanup) => {
      if (!button || !count || !enabled || typeof IntersectionObserver === 'undefined') return;
      const observer = new IntersectionObserver((entries) => {
        if (button === edge.value && count === hidden.value && entries.some((entry) => entry.isIntersecting)) {
          show();
        }
      }, { rootMargin });
      // Let navigation scroll first. Reobserve each page to fill tall viewports.
      const frame = requestAnimationFrame(() => observer.observe(button));
      onCleanup(() => {
        cancelAnimationFrame(frame);
        observer.disconnect();
      });
    }, { flush: 'post' });
  };
  observeEdge(marker, start, showEarlier, '480px 0px 0px');
  observeEdge(laterMarker, remaining, showLater, '0px 0px 480px');

  const beforePrint = () => { printing.value = active.value; };
  const afterPrint = () => { printing.value = false; };
  onMounted(() => {
    window.addEventListener('beforeprint', beforePrint);
    window.addEventListener('afterprint', afterPrint);
  });
  onBeforeUnmount(() => {
    window.removeEventListener('beforeprint', beforePrint);
    window.removeEventListener('afterprint', afterPrint);
  });

  return { start, remaining, messages, reset, reveal, setMarker, setLaterMarker, showEarlier, showLater };
}
