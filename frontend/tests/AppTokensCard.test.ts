import { QueryClient, VueQueryPlugin } from '@tanstack/vue-query';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { api } from '@/api/client';
import AppTokensCard from '@/components/AppTokensCard.vue';
import { copyTextWithFallback } from '@/utils/clipboard';

vi.mock('@/api/client', () => ({
  api: { get: vi.fn(), post: vi.fn(), del: vi.fn() },
  isHttpError: (error: { status?: number }) => Boolean(error.status),
}));
vi.mock('@/utils/clipboard', () => ({ copyTextWithFallback: vi.fn() }));
enableAutoUnmount(afterEach);

const path = '/api/bff/me/app-tokens';
const token = { id: 'test-id', name: 'Calendar', created_at: '2026-01-01T10:00:00Z' };
const secret = 'test-one-time-secret';

async function render(app_tokens: typeof token[] = []) {
  vi.mocked(api.get).mockResolvedValueOnce({ app_tokens });
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const wrapper = mount(AppTokensCard, { global: { plugins: [[VueQueryPlugin, { queryClient: client }]] } });
  await flushPromises();
  return { wrapper, client };
}

it('shows and copies a new secret only once and caches only the list metadata', async () => {
  const { wrapper, client } = await render();
  vi.mocked(api.post).mockResolvedValueOnce({ app_token: token, token: secret });
  vi.mocked(api.get).mockResolvedValueOnce({ app_tokens: [token] });
  vi.mocked(copyTextWithFallback).mockResolvedValueOnce(true);
  await wrapper.get('input').setValue('  ');
  expect(wrapper.get('button[type=submit]').attributes('disabled')).toBeDefined();
  await wrapper.get('input').setValue(' Calendar ');
  await wrapper.get('form').trigger('submit');
  await flushPromises();
  expect(api.post).toHaveBeenCalledWith(path, { name: 'Calendar' }, expect.anything());
  expect(wrapper.get('code').text()).toBe(secret);
  expect(wrapper.text()).toContain('Calendar');
  expect(JSON.stringify(client.getQueriesData({}))).not.toContain(secret);
  expect(client.getMutationCache().getAll()).toEqual([]);
  const [copy, done] = wrapper.findAll('[role=status] button');
  await copy.trigger('click');
  expect(copyTextWithFallback).toHaveBeenCalledWith(secret, expect.anything());
  await done.trigger('click');
  expect(wrapper.html()).not.toContain(secret);
  expect(wrapper.get('input').element.value).toBe('');
});

it.each([204, 404])('confirms by name and refreshes after revoke (%s)', async (status) => {
  const { wrapper } = await render([token]);
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
  const button = wrapper.get('button.danger');
  await button.trigger('click');
  expect(confirm).toHaveBeenCalledWith(expect.stringContaining(token.name));
  expect(api.del).not.toHaveBeenCalled();
  if (status === 404) vi.mocked(api.del).mockRejectedValueOnce({ status });
  else vi.mocked(api.del).mockResolvedValueOnce(undefined);
  vi.mocked(api.get).mockResolvedValueOnce({ app_tokens: [] });
  await button.trigger('click');
  await flushPromises();
  expect(api.del).toHaveBeenCalledWith(`${path}/${token.id}`, expect.anything());
  expect(wrapper.text()).toContain('No active app tokens.');
  expect(wrapper.find('[role=alert]').exists()).toBe(false);
});
