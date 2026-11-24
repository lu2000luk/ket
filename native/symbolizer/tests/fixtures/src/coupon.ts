// Source map fixture source, Ket's own; minified with esbuild by ../gen.sh.
export function applyCoupon(cart: { total: number }, code: string): number {
  if (code.length === 0) {
    throw new TypeError("empty coupon");
  }
  return cart.total * 0.9;
}

export function checkout(cart: { total: number }): number {
  return applyCoupon(cart, "");
}

checkout({ total: 10 });
