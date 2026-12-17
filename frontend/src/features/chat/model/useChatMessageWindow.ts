import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch, type Ref } from 'vue';
import type { ChatBranchMessage } from '@/types/api';

const PAGE_SIZE = 6;

// Keep the full branch for search, actions and navigation. Only grow the mounted
// suffix: appending a reply must never evict a message the user is reading.
export function useChatMessageWindow(branch: Ref<ChatBranchMessage[]>, active: Ref<boolean>) {
  const first = ref(0);
  const printing = ref(false);
  const marker = ref<HTMLElement | null>(null);
  const start = computed(() => printing.value ? 0 : first.value);
  const messages = computed(() => branch.value.slice(start.value).map((msg, offset) => ({
    msg, idx: start.value + offset,
  })));

  const reset = () => {
    first.value = Math.max(0, branch.value.length - PAGE_SIZE);
  };
  watch(() => branch.value.length, (length) => {
    first.value = Math.min(first.value, Math.max(0, length - PAGE_SIZE));
  });

  const reveal = (id: number) => {
    const index = branch.value.findIndex((message) => message.id === id);
    if (index >= 0 && index < first.value) first.value = index;
  };

  const setMarker = (el: unknown) => {
    marker.value = el instanceof HTMLElement ? el : null;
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

  watch([marker, start, active], ([button, index, enabled], _, onCleanup) => {
    if (!button || !index || !enabled || typeof IntersectionObserver === 'undefined') return;
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting) && button === marker.value && index === start.value) {
        void showEarlier();
      }
    }, { rootMargin: '480px 0px 0px' });
    // Let initial scroll-to-last run first. Reobserve after each page so short
    // messages keep filling a tall viewport even if the marker never leaves it.
    const frame = requestAnimationFrame(() => observer.observe(button));
    onCleanup(() => {
      cancelAnimationFrame(frame);
      observer.disconnect();
    });
  }, { flush: 'post' });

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

  return { start, messages, reset, reveal, setMarker, showEarlier };
}
