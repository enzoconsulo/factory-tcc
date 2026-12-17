import { useState } from "react";

// The cart page, with its totals.
export function CartPage({ lines }: { lines: string[] }) {
  const [open] = useState(false);
  return <div>{open && lines.length}</div>;
}

export const Badge = ({ count }: { count: number }) => <span>{count}</span>;

export const pageTitle = "Cart";

// A button that forwards its ref.
export const Button = React.forwardRef<HTMLButtonElement, Props>((props, ref) => (
  <button ref={ref} {...props} />
));
