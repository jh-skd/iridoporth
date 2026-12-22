import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { render } from "@testing-library/react";
import { createElement } from "react";
import { describe, expect, it } from "vitest";
import { IridoporthMark } from "./IridoporthMark";

const RECT_ATTRS = ["x", "y", "width", "height", "rx", "stroke-width"] as const;
const PATH_ATTRS = ["d", "stroke-width", "stroke-linecap", "opacity"] as const;

describe("IridoporthMark", () => {
  it("matches public/favicon.svg geometry exactly and defaults to decorative currentColor stroke", () => {
    const faviconSource = readFileSync(
      resolve(import.meta.dirname, "../../../public/favicon.svg"),
      "utf8",
    );
    const parsedFavicon = new DOMParser().parseFromString(
      faviconSource,
      "image/svg+xml",
    );
    expect(parsedFavicon.querySelector("parsererror")).toBeNull();

    const faviconSvg = parsedFavicon.querySelector("svg");
    const faviconRect = parsedFavicon.querySelector("rect");
    const faviconPaths = [...parsedFavicon.querySelectorAll("path")];

    expect(faviconSvg).not.toBeNull();
    expect(faviconRect).not.toBeNull();
    expect(faviconPaths.length).toBe(2);

    const { container } = render(createElement(IridoporthMark));
    const markSvg = container.querySelector("svg");
    const markRect = container.querySelector("rect");
    const markPaths = [...container.querySelectorAll("path")];

    expect(markSvg).not.toBeNull();
    expect(markRect).not.toBeNull();
    expect(markSvg?.getAttribute("viewBox")).toBe(
      faviconSvg?.getAttribute("viewBox"),
    );
    expect(markSvg?.getAttribute("fill")).toBe("none");
    expect(markSvg?.getAttribute("stroke")).toBe("currentColor");
    expect(markSvg?.getAttribute("aria-hidden")).toBe("true");

    for (const attr of RECT_ATTRS) {
      expect(markRect?.getAttribute(attr), `rect ${attr}`).toBe(
        faviconRect?.getAttribute(attr),
      );
    }

    expect(markPaths).toHaveLength(faviconPaths.length);
    faviconPaths.forEach((faviconPath, index) => {
      const markPath = markPaths[index];
      expect(markPath, `path[${index}]`).toBeDefined();
      for (const attr of PATH_ATTRS) {
        expect(markPath?.getAttribute(attr), `path[${index}] ${attr}`).toBe(
          faviconPath.getAttribute(attr),
        );
      }
    });
  });
});
