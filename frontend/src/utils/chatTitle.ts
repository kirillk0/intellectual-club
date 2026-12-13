import { translate } from '@/i18n';

type ChatTitleParams = {
  botName?: string | null;
  note?: string | null;
};

export const formatChatBaseTitle = ({ botName, note }: ChatTitleParams): string => {
  const name = botName?.trim();
  const bot = !name || name === '(No bot)' ? translate('(No bot)') : name;
  const chatNote = String(note || '').trim();
  return chatNote ? `${chatNote} - ${bot}` : bot;
};

export const formatChatFullTitle = ({ botName, note }: ChatTitleParams): string => {
  return formatChatBaseTitle({ botName, note });
};
