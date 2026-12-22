import type { SVGProps } from "react";

export function IridoporthMark(props: SVGProps<SVGSVGElement>) {
  return (
    <svg
      xmlns="http://www.w3.org/2000/svg"
      viewBox="0 0 32 32"
      fill="none"
      stroke="currentColor"
      aria-hidden="true"
      {...props}
    >
      <rect x="6" y="2" width="20" height="28" rx="10" strokeWidth="2" />
      <path
        d="M11.5 11.5C11.5 8.5 13.5 6.5 16 6"
        strokeWidth="1.6"
        strokeLinecap="round"
        opacity="0.55"
      />
      <path
        d="M7.5 21.5C12.2 19.2 19.8 19.2 24.5 21.5"
        strokeWidth="1.75"
        strokeLinecap="round"
      />
    </svg>
  );
}
