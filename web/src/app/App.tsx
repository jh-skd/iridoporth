import { useState } from "react";
import { RouterProvider } from "react-router";
import { LocaleProvider } from "@/locales";
import { ThemeProvider } from "@/preferences";
import { createAppRouter } from "./router";

export function App() {
  const [router] = useState(createAppRouter);

  return (
    <ThemeProvider>
      <LocaleProvider>
        <RouterProvider router={router} />
      </LocaleProvider>
    </ThemeProvider>
  );
}
