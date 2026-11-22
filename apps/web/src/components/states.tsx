// Loading, empty, no-access and error states every page reuses (08 §2.6, §2.8: 403 is inline, not a redirect).
import { type ErrorComponentProps, Link, useRouter } from "@tanstack/react-router";
import { CircleAlert, Construction, Lock, SearchX } from "lucide-react";
import type { ReactNode } from "react";
import { Alert, AlertDescription, AlertTitle } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import {
  Empty,
  EmptyContent,
  EmptyDescription,
  EmptyHeader,
  EmptyMedia,
  EmptyTitle,
} from "@/components/ui/empty";
import { Skeleton } from "@/components/ui/skeleton";
import { ApiError } from "@/lib/api";
import { t } from "@/lib/i18n";
import { errorMessage } from "@/lib/toast";

export function PageSkeleton() {
  return (
    <div
      className="flex flex-col gap-4 p-6"
      role="status"
      aria-busy="true"
      aria-label={t("state.loading")}
    >
      <Skeleton className="h-7 w-64" />
      <Skeleton className="h-4 w-96" />
      <Skeleton className="h-48 w-full" />
    </div>
  );
}

function State({
  icon,
  title,
  description,
  children,
  level = 2,
}: {
  icon: ReactNode;
  title: string;
  description?: string;
  children?: ReactNode;
  /** 1 when the state is the whole page (not found, not built), 2 when inline under a page heading. */
  level?: 1 | 2;
}) {
  return (
    <Empty>
      <EmptyHeader>
        <EmptyMedia variant="icon">{icon}</EmptyMedia>
        <EmptyTitle role="heading" aria-level={level}>
          {title}
        </EmptyTitle>
        {description && <EmptyDescription>{description}</EmptyDescription>}
      </EmptyHeader>
      {children && <EmptyContent>{children}</EmptyContent>}
    </Empty>
  );
}

export function NoAccess({ description }: { description?: string }) {
  return (
    <State
      icon={<Lock aria-hidden />}
      title={t("state.no_access")}
      description={description ?? t("state.no_access_body")}
    />
  );
}

export function NotFound() {
  return (
    <State
      level={1}
      icon={<SearchX aria-hidden />}
      title={t("state.not_found")}
      description={t("state.not_found_body")}
    >
      <Button variant="outline" render={<Link to="/" />}>
        {t("state.go_home")}
      </Button>
    </State>
  );
}

/** A nav area whose page is built by a later roadmap step. */
export function NotBuilt({ area }: { area: string }) {
  return (
    <State
      level={1}
      icon={<Construction aria-hidden />}
      title={t("state.not_built", { area })}
      description={t("state.not_built_body")}
    />
  );
}

/** Inline error for a failed query: 403 → no access, else the message with a retry. */
export function QueryError({ error, retry }: { error: unknown; retry?: () => void }) {
  if (error instanceof ApiError && error.status === 403) return <NoAccess />;
  return (
    <Alert variant="error" className="m-6 w-auto">
      <CircleAlert aria-hidden />
      <AlertTitle>{t("error.title")}</AlertTitle>
      <AlertDescription>
        <p>{errorMessage(error)}</p>
        {retry && (
          <Button size="sm" variant="outline" className="mt-2" onClick={retry}>
            {t("state.retry")}
          </Button>
        )}
      </AlertDescription>
    </Alert>
  );
}

/** Route error boundary (`errorComponent`). */
export function RouteError({ error, reset }: ErrorComponentProps) {
  const router = useRouter();
  return (
    <QueryError
      error={error}
      retry={() => {
        reset();
        router.invalidate();
      }}
    />
  );
}
