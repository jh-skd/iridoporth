import type { MessageCatalog } from "./index";

export const zhMessages = {
  "brand.name": "Iridoporth",
  "meta.title": "Iridoporth",
  "skip.toMain": "跳至主要内容",
  "nav.primary": "主导航",
  "locale.switchLabel": "切换为英文",
  "locale.toggleText": "EN",
  "theme.switchToDark": "切换为深色主题",
  "theme.switchToLight": "切换为浅色主题",
  "home.tagline": "透过万米之上的舷窗，欢迎造访云顶俱乐部",
  "home.skyAlt.dawn": "舷窗外的晨曦云海",
  "home.skyAlt.day": "舷窗外的白昼云海",
  "home.skyAlt.dusk": "舷窗外的黄昏云海",
  "home.skyAlt.night": "舷窗外的夜空云海",
  "notFound.code": "404",
  "notFound.title": "页面未找到",
  "notFound.description": "你访问的页面不存在。",
  "notFound.backHome": "返回首页",
} as const satisfies MessageCatalog;
