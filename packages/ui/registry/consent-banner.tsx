"use client";
// Ket cookie consent banner (06 §5.3.5), shadcn registry item: `npx shadcn add https://<ket-host>/r/consent-banner.json`.
// You own this file: restyle it freely, but keep the guards: "Reject all" as prominent as "Accept all" on the
// first layer, nothing pre-ticked, a settings layer, and a way back in (`ket.consent.showSettings()`).
import type { BannerConfig, Ket, Purpose } from "@ket/js";
import { useCallback, useEffect, useId, useRef, useState } from "react";

const TEXT: Record<string, string> = {
  title: "Privacy choices",
  description:
    "We use cookies and similar technologies to understand and improve this site. Choose what you allow; you can change it at any time.",
  accept_all: "Accept all",
  reject_all: "Reject all",
  customize: "Customize",
  save: "Save choices",
  close: "Back",
  settings: "Privacy settings",
  analytics: "Analytics",
  analytics_description: "Measure how the site is used, so we can improve it.",
  marketing: "Marketing",
  marketing_description:
    "Measure campaigns and tailor ads (the sale or sharing of data under CCPA).",
  personalization: "Personalization",
  personalization_description: "Adapt content and features to how you use them.",
  replay: "Session replay",
  replay_description: "Record how pages are used, to find and fix problems.",
  ai_logging: "AI conversations",
  ai_logging_description: "Keep AI prompts and answers linked to you, to improve them.",
  privacy_policy: "Privacy policy",
  cookie_policy: "Cookie policy",
  imprint: "Imprint",
};

export interface ConsentBannerProps {
  ket: Pick<Ket, "consent">;
  locale?: string;
  /** Show the floating "Privacy settings" button after a decision. Default true. */
  settingsLink?: boolean;
}

export function ConsentBanner({ ket, locale, settingsLink = true }: ConsentBannerProps) {
  const [layer, setLayer] = useState<0 | 1 | 2>(0);
  const [cfg, setCfg] = useState<Partial<BannerConfig>>({});
  const [picked, setPicked] = useState<Partial<Record<Purpose, boolean>>>({});
  const id = useId();
  const title = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    let live = true;
    void ket.consent.ready.then(() => {
      if (!live) return;
      setCfg(ket.consent.banner ?? {});
      if (ket.consent.needsPrompt && ket.consent.banner?.show !== false) setLayer(1);
    });
    const open = () => setLayer(2);
    window.addEventListener("ket:consent-settings", open);
    return () => {
      live = false;
      window.removeEventListener("ket:consent-settings", open);
    };
  }, [ket]);

  useEffect(() => {
    if (layer === 2) {
      const st = ket.consent.get();
      setPicked(Object.fromEntries(Object.entries(st).map(([p, s]) => [p, s === "granted"])));
    }
    if (layer) title.current?.focus();
  }, [layer, ket]);

  const lang = locale ?? (typeof navigator !== "undefined" ? navigator.language : "en");
  const t = {
    ...TEXT,
    ...cfg.texts?.[cfg.default_locale ?? "en"],
    ...cfg.texts?.[lang.split("-")[0]],
    ...cfg.texts?.[lang],
  };
  const purposes = cfg.purposes ?? ["analytics", "marketing", "personalization"];

  const decide = useCallback(
    (u: Partial<Record<Purpose, boolean>>) => {
      ket.consent.set(u, {
        source: "banner",
        ...(cfg.version ? { bannerVersion: cfg.version } : {}),
      });
      setLayer(0);
    },
    [ket, cfg.version],
  );
  const all = (v: boolean) => Object.fromEntries(purposes.map((p) => [p, v]));

  const btn =
    "inline-flex min-h-10 items-center justify-center rounded-md border px-4 text-sm font-medium transition-transform duration-150 ease-out active:scale-[0.97] focus-visible:outline-2 focus-visible:outline-offset-2 motion-reduce:transition-none";
  const solid = `${btn} border-foreground bg-foreground text-background`;
  const quiet = `${btn} border-border bg-transparent`;

  if (!layer)
    return settingsLink && !ket.consent.needsPrompt ? (
      <button
        type="button"
        className={`${quiet} fixed bottom-4 left-4 z-50 bg-background shadow`}
        onClick={() => setLayer(2)}
      >
        {t.settings}
      </button>
    ) : null;

  const modal = cfg.layout === "modal";
  return (
    <div
      className={
        modal
          ? "fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
          : `pointer-events-none fixed bottom-0 z-50 flex justify-center p-4 ${cfg.layout === "box" ? "left-0 max-w-md" : "inset-x-0"}`
      }
    >
      <section
        role="dialog"
        aria-modal={modal}
        aria-labelledby={`${id}-t`}
        aria-describedby={`${id}-d`}
        onKeyDown={(e) => {
          if (e.key === "Escape" && layer === 2) setLayer(1);
        }}
        className="pointer-events-auto w-full max-w-4xl rounded-xl border bg-background p-5 text-foreground shadow-lg motion-safe:animate-in motion-safe:fade-in motion-safe:slide-in-from-bottom-2"
      >
        <h2
          ref={title}
          id={`${id}-t`}
          tabIndex={-1}
          className="mb-1.5 text-base font-semibold outline-none"
        >
          {layer === 2 ? t.settings : t.title}
        </h2>
        <p id={`${id}-d`} className="text-sm text-muted-foreground">
          {t.description}
        </p>
        {cfg.links && (
          <nav className="mt-2 flex flex-wrap gap-x-4 text-sm">
            {Object.entries(cfg.links).map(([k, u]) =>
              u && /^https?:\/\//i.test(u) ? (
                <a
                  key={k}
                  href={u}
                  target="_blank"
                  rel="noopener"
                  className="underline underline-offset-2"
                >
                  {t[k]}
                </a>
              ) : null,
            )}
          </nav>
        )}
        {layer === 2 && (
          <fieldset className="mt-4 grid gap-3">
            <legend className="sr-only">{t.settings}</legend>
            {purposes.map((p) => (
              <label key={p} className="flex cursor-pointer items-start justify-between gap-4">
                <span>
                  <span className="block font-medium">{t[p]}</span>
                  <span id={`${id}-${p}`} className="block text-[13px] text-muted-foreground">
                    {t[`${p}_description`]}
                  </span>
                </span>
                <input
                  type="checkbox"
                  role="switch"
                  aria-describedby={`${id}-${p}`}
                  checked={!!picked[p]}
                  aria-checked={!!picked[p]}
                  onChange={(e) => setPicked({ ...picked, [p]: e.target.checked })}
                  className="mt-1 size-4 accent-foreground"
                />
              </label>
            ))}
          </fieldset>
        )}
        <div className="mt-4 flex flex-wrap justify-end gap-2">
          {layer === 2 ? (
            <button type="button" className={quiet} onClick={() => setLayer(1)}>
              {t.close}
            </button>
          ) : (
            <button type="button" className={quiet} onClick={() => setLayer(2)}>
              {t.customize}
            </button>
          )}
          <button type="button" className={solid} onClick={() => decide(all(false))}>
            {t.reject_all}
          </button>
          <button type="button" className={solid} onClick={() => decide(all(true))}>
            {t.accept_all}
          </button>
          {layer === 2 && (
            <button type="button" className={solid} onClick={() => decide(picked)}>
              {t.save}
            </button>
          )}
        </div>
      </section>
    </div>
  );
}
