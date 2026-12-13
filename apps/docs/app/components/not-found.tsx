import { Link } from "react-router";

/** The 404 and error page: the root error boundary and the static targets' `404.html` (30 §11.4, §12.1). */
export function NotFound({
  missing,
  found,
  home,
}: {
  missing: boolean;
  found: { to: string; title: string }[];
  home: string;
}) {
  return (
    <main className="mx-auto flex min-h-dvh max-w-[480px] flex-col justify-center gap-4 px-4">
      <title>{missing ? "Page not found · Ket docs" : "Error · Ket docs"}</title>
      <h1 className="font-semibold text-section">
        {missing ? "Page not found" : "Something went wrong"}
      </h1>
      {found.length > 0 && (
        <nav aria-label="Similar pages">
          <ul className="flex flex-col border-gray-400 border-y py-1">
            {found.map((s) => (
              <li key={s.to}>
                <Link
                  to={s.to}
                  className="flex min-h-8 items-center rounded-lg px-2 text-body text-muted-foreground outline-none hover:bg-gray-200 hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
                >
                  {s.title}
                </Link>
              </li>
            ))}
          </ul>
        </nav>
      )}
      <Link to={home} className="text-body text-brand-text underline underline-offset-4">
        Ket docs
      </Link>
    </main>
  );
}
