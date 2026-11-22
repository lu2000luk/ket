/* Native fixture source (ELF / Mach-O dSYM / Breakpad), Ket's own; built by ../gen.sh. */
__attribute__((noinline)) static int apply_coupon(int *cart) {
  return cart[1] / cart[0];
}

__attribute__((noinline)) int checkout(int *cart) {
  return apply_coupon(cart) + 1;
}

int main(void) {
  int cart[2] = {0, 1};
  return checkout(cart);
}
