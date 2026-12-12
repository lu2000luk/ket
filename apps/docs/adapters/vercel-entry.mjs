// The Vercel function (30 §12.2), bundled by adapters/vercel.ts with the server build and its dependencies. The
// routes rewrite the dynamic paths to this function with the original path in `__ket_path`.
import { createRequestListener } from "@react-router/node";
import * as build from "../build/server/index.js";

const listener = createRequestListener({ build, mode: "production" });

export default function handler(req, res) {
  const url = new URL(req.url ?? "/", "http://function.invalid");
  const path = url.searchParams.get("__ket_path");
  if (path?.startsWith("/") && !path.startsWith("//")) {
    url.searchParams.delete("__ket_path");
    req.url = path + url.search;
  }
  return listener(req, res);
}
