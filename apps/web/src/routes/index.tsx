import { createFileRoute, Link } from "@tanstack/react-router";

export const Route = createFileRoute("/")({
  component: () => (
    <main>
      <h1>Ket</h1>
      <Link to="/spike/gallery">Gallery</Link>
    </main>
  ),
});
