(() => {
  const root = document.documentElement;
  let storedTheme = null;
  let storedLocale = null;

  try {
    storedTheme = window.localStorage.getItem("irido:theme");
    storedLocale = window.localStorage.getItem("irido:locale");
  } catch {
    // Restricted storage contexts fall back to system theme and browser language.
  }

  if (storedTheme === "light" || storedTheme === "dark") {
    root.dataset.theme = storedTheme;
  } else {
    delete root.dataset.theme;
  }

  if (storedLocale === "en" || storedLocale === "zh-CN") {
    root.lang = storedLocale;
  } else {
    const lang =
      typeof navigator !== "undefined" && typeof navigator.language === "string"
        ? navigator.language.toLowerCase()
        : "";
    root.lang = lang.startsWith("zh") ? "zh-CN" : "en";
  }
})();
