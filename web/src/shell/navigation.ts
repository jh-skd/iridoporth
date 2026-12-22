import type { MessageKey } from "@/locales";

export interface NavItem {
  to: string;
  labelKey: MessageKey;
}

// Keep empty until a second route ships so AppShell never renders an empty <nav> landmark.
export const NAV_ITEMS: readonly NavItem[] = [];
