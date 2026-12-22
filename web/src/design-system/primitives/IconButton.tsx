import type { VariantProps } from "class-variance-authority";
import { Slot } from "radix-ui";
import type { ButtonHTMLAttributes } from "react";
import { cn } from "../cn";
import { buttonVariants } from "./Button";

const ICON_SIZE_CLASSES = {
  sm: "h-8 w-8 p-0",
  md: "h-10 w-10 p-0",
} as const;

export interface IconButtonProps
  extends Omit<ButtonHTMLAttributes<HTMLButtonElement>, "aria-label">,
    VariantProps<typeof buttonVariants> {
  "aria-label": string;
  asChild?: boolean;
}

export function IconButton({
  "aria-label": ariaLabel,
  asChild = false,
  className,
  size = "md",
  type,
  variant = "ghost",
  ...props
}: IconButtonProps) {
  const resolvedSize = size ?? "md";
  const classes = cn(
    buttonVariants({ variant, size: resolvedSize }),
    ICON_SIZE_CLASSES[resolvedSize],
    className,
  );

  if (asChild) {
    return <Slot.Root aria-label={ariaLabel} className={classes} {...props} />;
  }

  return (
    <button
      aria-label={ariaLabel}
      type={type ?? "button"}
      className={classes}
      {...props}
    />
  );
}
