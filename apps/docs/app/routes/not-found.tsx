import { NotFound } from "../components/not-found.tsx";

// `<base>/_404`, prerendered for the static hosts only and copied to their `404.html` (30 §12.1): a 200 page, since
// prerendering refuses other statuses. The Docker server answers a real 404 with similar pages instead.
export function meta() {
  return [{ name: "robots", content: "noindex" }];
}

export default function NotFoundPage() {
  return <NotFound missing found={[]} home="/" />;
}
