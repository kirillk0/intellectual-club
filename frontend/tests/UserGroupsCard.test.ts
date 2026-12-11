import { QueryClient, VueQueryPlugin } from '@tanstack/vue-query';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { api } from '@/api/client';
import UserGroupsCard from '@/components/UserGroupsCard.vue';

vi.mock('@/api/client', () => ({ api: { get: vi.fn() } }));
vi.mock('@/features/stack/useStackNavigation', () => ({ useStackNavigation: () => ({ open: vi.fn() }) }));
enableAutoUnmount(afterEach);

const get = vi.mocked(api.get);
const groups = { groups: [{ id: 5, name: 'Design' }, { id: 8, name: 'Marketing' }] };
const empty = { shared_by_me: [], shared_with_me: [] };

function render() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return mount(UserGroupsCard, { global: { plugins: [[VueQueryPlugin, { queryClient }]] } });
}

it('loads resources only for the expanded group and separates incoming and outgoing links', async () => {
  get.mockResolvedValueOnce(groups).mockResolvedValueOnce({
    shared_by_me: [{ id: 1, type: 'knowledge_block', name: 'Notes' }],
    shared_with_me: [{ id: 1, type: 'chat', name: 'Discussion' }],
  }).mockResolvedValueOnce(empty);
  const wrapper = render();
  await flushPromises();
  expect(get).toHaveBeenCalledTimes(1);
  expect(get).toHaveBeenCalledWith('/api/bff/me/groups', expect.anything());
  const [first, second] = wrapper.findAll('button');
  await first.trigger('click');
  await flushPromises();
  expect(get).toHaveBeenLastCalledWith('/api/bff/me/groups/5/resources', expect.anything());
  const [outgoing, incoming] = wrapper.findAll('.group-resources section');
  expect(outgoing.get('h4').text()).toBe('Shared by me');
  expect(outgoing.get('a').attributes('href')).toBe('/catalogs/knowledge-blocks/1');
  expect(incoming.get('h4').text()).toBe('Shared with me');
  expect(incoming.get('a').attributes('href')).toBe('/chats/1');
  await second.trigger('click');
  await flushPromises();
  expect(get).toHaveBeenLastCalledWith('/api/bff/me/groups/8/resources', expect.anything());
  expect(first.attributes('aria-expanded')).toBe('false');
  expect(wrapper.findAll('a')).toHaveLength(0);
  expect(wrapper.text()).toContain('You haven’t shared any resources with this group.');
  expect(wrapper.text()).toContain('No resources have been shared with you through this group.');
});

it('shows a membership empty state without fetching any resources', async () => {
  get.mockResolvedValueOnce({ groups: [] });
  const wrapper = render();
  await flushPromises();
  expect(wrapper.text()).toContain('You are not a member of any groups.');
  expect(get).toHaveBeenCalledTimes(1);
});

it('retries a failed resource read without discarding the group list', async () => {
  get.mockResolvedValueOnce(groups).mockRejectedValueOnce(new Error('Error')).mockResolvedValueOnce(empty);
  const wrapper = render();
  await flushPromises();
  await wrapper.get('button').trigger('click');
  await flushPromises();
  expect(wrapper.text()).toContain('Failed to load group resources.');
  await wrapper.get('.group-resources button').trigger('click');
  await flushPromises();
  expect(wrapper.text()).toContain('Shared with me');
  expect(wrapper.text()).toContain('Marketing');
});
