import { round } from "./math";

/**
 * Formats a price in cents as a currency string.
 * @param cents the amount
 */
export function formatPrice(
  cents: number,
  currency = "BRL",
): string {
  return `${round(cents / 100)} ${currency}`;
}

// The largest cart the shop accepts.
export const MAX_ITEMS = 50;

export interface CartLine {
  sku: string;
  quantity: number;
}

export type Money = { cents: number };

// Adds two amounts.
export const add = (a: number, b: number): number => a + b;

function internal() {
  return 1;
}

export class Cart {
  lines: CartLine[] = [];
}

export { internal };
export default Cart;
