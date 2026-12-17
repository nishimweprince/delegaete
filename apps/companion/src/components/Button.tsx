import { cva, type VariantProps } from "class-variance-authority";
import type { ComponentPropsWithRef } from "react";

const variants = cva("button", {
  variants: { variant: { primary: "button-primary", quiet: "button-quiet", plain: "button-plain" } },
  defaultVariants: { variant: "quiet" },
});

export function Button({ variant, className, ...props }: ComponentPropsWithRef<"button"> & VariantProps<typeof variants>) {
  return <button type="button" className={variants({ variant, className })} {...props} />;
}
