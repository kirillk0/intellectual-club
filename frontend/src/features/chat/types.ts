import type { ActiveToolBinding as ApiActiveToolBinding, KnowledgeBlock, ToolInstanceOption } from '@/types/api';

export type ChatBindingKind = 'bot_block' | 'personal_block' | 'bot_tool' | 'personal_tool';

export type ChatBindingOption = {
  kind: ChatBindingKind;
  binding_id: number;
  target: { id: number } | Pick<ToolInstanceOption, 'id' | 'type' | 'type_title' | 'outlet_online'>;
  name: string;
  alias: string | null;
  sequence: number;
  base_enabled: boolean;
  override_enabled: boolean | null;
  effective_enabled: boolean;
  shadowed: boolean;
};

export type ChatBindingOverride = Pick<ChatBindingOption, 'kind' | 'binding_id'> & { enabled: boolean | null };

export type BlockSource = 'bot' | 'personal' | 'chat' | 'config' | 'user';

export type LinkedBlock = {
  block: KnowledgeBlock;
  source: BlockSource;
  order: number;
};

export type ActiveToolInstance = {
  id: number;
  name: string;
  type: string;
  outlet_online: boolean;
};

export type ActiveToolBinding = ApiActiveToolBinding & {
  enabled: boolean;
};

export type ChatMessageSearchHit = {
  id: number;
  role: 'user' | 'assistant';
  content: string;
  snippet?: string;
  created_at?: string | null;
  finished_at?: string | null;
  llm_configuration_id?: number | null;
  llm_configuration_label_snapshot?: string | null;
};

export type BranchSearchResults = {
  active: ChatMessageSearchHit[];
  inactive: ChatMessageSearchHit[];
};

export type LeftPanelTab = 'messages' | 'prompt';

export const SOURCE_LABELS: Record<BlockSource, string> = {
  bot: 'Bot',
  personal: 'Personal blocks for this bot',
  chat: 'Chat',
  config: 'Configuration',
  user: 'User',
};
