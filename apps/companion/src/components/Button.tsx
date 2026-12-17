import { cva, type VariantProps } from "class-variance-authority";
import type { ButtonHTMLAttributes } from "react";

const variants = cva("button", {
  variants: { variant: { primary: "button-primary", quiet: "button-quiet", plain: "button-plain" } },
  defaultVariants: { variant: "quiet" },
});

export function Button({ variant, className, ...props }: ButtonHTMLAttributes<HTMLButtonElement> & VariantProps<typeof variants>) {
  return <button type="button" className={variants({ variant, className })} {...props} />;
}
