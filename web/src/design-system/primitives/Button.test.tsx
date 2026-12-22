import { render, screen } from "@testing-library/react";
import { describe, expect, it } from "vitest";
import { Button } from "./Button";
import { IconButton } from "./IconButton";

describe("Button", () => {
  it("defaults to type='button' with primary semantic classes", () => {
    render(<Button>Open</Button>);

    const button = screen.getByRole("button", { name: "Open" });
    expect(button).toHaveAttribute("type", "button");
    expect(button).toHaveClass("bg-accent", "text-accent-fg");
  });

  it("supports variant, size, explicit type, and disabled state", () => {
    const { rerender } = render(
      <Button variant="secondary" size="sm" type="submit">
        Save
      </Button>,
    );

    const secondary = screen.getByRole("button", { name: "Save" });
    expect(secondary).toHaveAttribute("type", "submit");
    expect(secondary).toHaveClass("border", "border-border", "bg-surface");

    rerender(
      <Button variant="ghost" size="md" disabled>
        Cancel
      </Button>,
    );

    const ghost = screen.getByRole("button", { name: "Cancel" });
    expect(ghost).toBeDisabled();
    expect(ghost).toHaveClass("bg-transparent", "text-fg");
    expect(ghost).toHaveClass("disabled:pointer-events-none");
  });

  it("renders a slotted anchor via Slot.Root when asChild is true", () => {
    render(
      <Button asChild variant="secondary">
        <a href="/about">About</a>
      </Button>,
    );

    const link = screen.getByRole("link", { name: "About" });
    expect(link.tagName).toBe("A");
    expect(link).toHaveAttribute("href", "/about");
    expect(link).not.toHaveAttribute("type");
    expect(link).toHaveClass("border", "border-border", "bg-surface");
  });
});

describe("IconButton", () => {
  it("exposes its required aria-label and defaults to type='button'", () => {
    render(
      <IconButton aria-label="Close dialog" variant="ghost" size="sm">
        <span aria-hidden="true">×</span>
      </IconButton>,
    );

    const button = screen.getByRole("button", { name: "Close dialog" });
    expect(button).toHaveAttribute("type", "button");
    expect(button).toHaveClass("text-fg");
  });

  it("supports asChild while keeping the accessible name and href", () => {
    render(
      <IconButton asChild aria-label="Home" variant="secondary">
        {/* biome-ignore lint/a11y/useAnchorContent: aria-label is injected by IconButton via Slot.Root */}
        <a href="/">
          <span aria-hidden="true">⌂</span>
        </a>
      </IconButton>,
    );

    const link = screen.getByRole("link", { name: "Home" });
    expect(link.tagName).toBe("A");
    expect(link).toHaveAttribute("href", "/");
    expect(link).not.toHaveAttribute("type");
    expect(link).toHaveClass("border", "border-border", "bg-surface");
  });
});
