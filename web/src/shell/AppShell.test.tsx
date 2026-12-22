import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { createMemoryRouter, RouterProvider } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { LocaleProvider } from "@/locales";
import { STORAGE_KEYS, ThemeProvider } from "@/preferences";
import { AppShell } from "./AppShell";

function mockMatchMedia(prefersDark: boolean) {
  const original = window.matchMedia;
  window.matchMedia = vi.fn().mockImplementation((query: string) => ({
    matches: query === "(prefers-color-scheme: dark)" ? prefersDark : false,
    media: query,
    onchange: null,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
    addListener: vi.fn(),
    removeListener: vi.fn(),
    dispatchEvent: vi.fn(),
  }));
  return () => {
    window.matchMedia = original;
  };
}

function renderShell() {
  const router = createMemoryRouter(
    [
      {
        path: "/",
        element: <AppShell />,
        children: [{ index: true, element: <div>Stage content</div> }],
      },
    ],
    { initialEntries: ["/"] },
  );

  return render(
    <ThemeProvider>
      <LocaleProvider>
        <RouterProvider router={router} />
      </LocaleProvider>
    </ThemeProvider>,
  );
}

describe("AppShell (T8)", () => {
  let restoreMatchMedia: () => void;

  beforeEach(() => {
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
    document.documentElement.lang = "en";
    restoreMatchMedia = mockMatchMedia(false);
  });

  afterEach(() => {
    restoreMatchMedia();
  });

  it("renders a skip link targeting #main-content and omits empty <nav> landmark", () => {
    renderShell();

    const skipLink = screen.getByRole("link", {
      name: "Skip to main content",
    });
    expect(skipLink).toHaveAttribute("href", "#main-content");

    const main = screen.getByRole("main");
    expect(main).toHaveAttribute("id", "main-content");
    expect(screen.queryByRole("navigation")).not.toBeInTheDocument();
  });

  it("toggles locale live and updates html[lang] and accessible labels", async () => {
    const user = userEvent.setup();
    renderShell();

    const localeButton = screen.getByRole("button", {
      name: "Switch to Chinese",
    });
    expect(localeButton).toHaveTextContent("中文");

    await user.click(localeButton);

    expect(document.documentElement.lang).toBe("zh-CN");
    expect(window.localStorage.getItem(STORAGE_KEYS.locale)).toBe("zh-CN");
    expect(
      screen.getByRole("link", { name: "跳至主要内容" }),
    ).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "切换为英文" }),
    ).toHaveTextContent("EN");
  });

  it("uses a dynamic action aria-label without aria-pressed on ThemeToggle", async () => {
    const user = userEvent.setup();
    renderShell();

    const darkToggle = screen.getByRole("button", {
      name: "Switch to dark theme",
    });
    expect(darkToggle).not.toHaveAttribute("aria-pressed");

    await user.click(darkToggle);

    expect(document.documentElement.dataset.theme).toBe("dark");
    const lightToggle = screen.getByRole("button", {
      name: "Switch to light theme",
    });
    expect(lightToggle).not.toHaveAttribute("aria-pressed");
  });
});
