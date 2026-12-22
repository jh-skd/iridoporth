import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { createMemoryRouter, RouterProvider } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { routes } from "@/app/router";
import { LocaleProvider } from "@/locales";
import { ThemeProvider } from "@/preferences";

function renderAt(initialEntry: string) {
  const router = createMemoryRouter(routes, {
    initialEntries: [initialEntry],
  });
  return render(
    <ThemeProvider>
      <LocaleProvider>
        <RouterProvider router={router} />
      </LocaleProvider>
    </ThemeProvider>,
  );
}

describe("HomePage & NotFoundPage (T9)", () => {
  const originalMatchMedia = window.matchMedia;

  beforeEach(() => {
    window.localStorage.clear();
    delete document.documentElement.dataset.theme;
    document.documentElement.lang = "en";
    window.matchMedia = vi.fn().mockImplementation((query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn(),
    }));
  });

  afterEach(() => {
    window.matchMedia = originalMatchMedia;
  });

  it("renders Home heading, exact EN tagline, high-priority sky image, and selectable caption without placeholders or cove glow", () => {
    const { container } = renderAt("/");

    const heading = screen.getByRole("heading", { level: 1 });
    expect(heading).toHaveTextContent("Iridoporth");

    const tagline = screen.getByText(
      "Through a porthole above the clouds — welcome to the Cloudtop Club.",
    );
    expect(tagline.closest("section")).not.toHaveClass("select-none");
    expect(heading.closest(".select-text")).not.toBeNull();

    const img = screen.getByRole("img");
    expect(img).toHaveAttribute("fetchpriority", "high");

    expect(
      container.querySelector("[data-cabin-cove], .irido-cove-rim"),
    ).toBeNull();
    expect(screen.queryByRole("link", { name: /blog/i })).toBeNull();
    expect(screen.queryByRole("link", { name: /gallery/i })).toBeNull();
  });

  it("renders the exact zh-CN tagline when locale is zh-CN", () => {
    document.documentElement.lang = "zh-CN";
    renderAt("/");

    expect(
      screen.getByText("透过万米之上的舷窗，欢迎造访云顶俱乐部"),
    ).toBeInTheDocument();
  });

  it("renders NotFoundPage on unknown routes and navigates back to Home via slotted Link button", async () => {
    const user = userEvent.setup();
    renderAt("/unknown-route");

    expect(
      screen.getByRole("heading", { name: "Page not found" }),
    ).toBeInTheDocument();

    const backLink = screen.getByRole("link", { name: "Back to home" });
    expect(backLink).toHaveAttribute("href", "/");

    await user.click(backLink);

    expect(
      screen.getByRole("heading", { level: 1, name: "Iridoporth" }),
    ).toBeInTheDocument();
  });
});
