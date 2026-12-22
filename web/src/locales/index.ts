import type { Locale } from "@/preferences/storage";
import { enMessages } from "./en";
import { zhMessages } from "./zh";

export type MessageKey = keyof typeof enMessages;
export type MessageCatalog = Record<MessageKey, string>;

export const MESSAGES = {
  en: enMessages,
  "zh-CN": zhMessages,
} as const satisfies Record<Locale, MessageCatalog>;

export { LocaleProvider, type LocaleState, useLocale } from "./LocaleProvider";
export { enMessages, zhMessages };
