import { createFileRoute } from "@tanstack/react-router";
import { type ReactNode, useState } from "react";
import { Section, SettingsPage } from "@/components/settings/kit";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { t } from "@/lib/i18n";
import { type Density, getDensity, getTheme, setDensity, setTheme, type Theme } from "@/lib/theme";
import { cn } from "@/lib/utils";

export const Route = createFileRoute("/account/appearance")({ component: Appearance });

function Choice<T extends string>({
  label,
  description,
  value,
  options,
  onChange,
}: {
  label: string;
  description: string;
  value: T;
  options: [T, string, ReactNode?][];
  onChange: (v: T) => void;
}) {
  return (
    <Section title={label} description={description} variant="bare">
      <RadioGroup
        aria-label={label}
        value={value}
        onValueChange={(v) => onChange(v as T)}
        className="grid grid-cols-2 gap-3 sm:grid-cols-3"
      >
        {options.map(([v, text, preview]) => (
          <Label
            key={v}
            className="flex cursor-pointer flex-col items-stretch gap-0 overflow-hidden rounded-xl border bg-card font-normal hover:border-gray-600 has-data-checked:border-brand has-data-checked:ring-1 has-data-checked:ring-brand"
          >
            {preview}
            <span className="flex items-center gap-2 px-3 py-2.5 text-body">
              <Radio value={v} />
              {text}
            </span>
          </Label>
        ))}
      </RadioGroup>
    </Section>
  );
}

const SWATCH = {
  light: {
    app: "bg-[#f4f4f5]",
    side: "bg-[#e4e4e7]",
    page: "bg-[#fcfcfc]",
    ink: "bg-[#a1a1aa]",
    faint: "bg-[#d4d4d8]",
  },
  dark: {
    app: "bg-[#18181b]",
    side: "bg-[#27272a]",
    page: "bg-[#202023]",
    ink: "bg-[#52525b]",
    faint: "bg-[#3f3f46]",
  },
};

/** A tiny drawing of the shell in one theme (sidebar dimmer than content, like the real one). */
function ThemePreview({ mode }: { mode: "light" | "dark" | "system" }) {
  const pane = (m: "light" | "dark") => {
    const c = SWATCH[m];
    return (
      <div className={cn("flex h-full flex-1 gap-1 p-1.5", c.app)}>
        <div className={cn("w-1/4 rounded-sm", c.side)} />
        <div className={cn("flex flex-1 flex-col gap-1 rounded-sm p-1", c.page)}>
          <div className={cn("h-1.5 w-1/2 rounded-full", c.ink)} />
          <div className={cn("h-1.5 w-3/4 rounded-full", c.faint)} />
        </div>
      </div>
    );
  };
  return (
    <div aria-hidden className="flex h-20 border-b">
      {mode === "system" ? (
        <>
          {pane("light")}
          {pane("dark")}
        </>
      ) : (
        pane(mode)
      )}
    </div>
  );
}

function Appearance() {
  const [theme, setThemeState] = useState<Theme>(getTheme);
  const [density, setDensityState] = useState<Density>(getDensity);
  return (
    <SettingsPage title={t("account.appearance")} description={t("appearance.page_body")}>
      <Choice
        label={t("appearance.theme")}
        description={t("appearance.theme_body")}
        value={theme}
        options={[
          ["light", t("appearance.light"), <ThemePreview key="l" mode="light" />],
          ["dark", t("appearance.dark"), <ThemePreview key="d" mode="dark" />],
          ["system", t("appearance.system"), <ThemePreview key="s" mode="system" />],
        ]}
        onChange={(v) => {
          setTheme(v);
          setThemeState(v);
        }}
      />
      <Choice
        label={t("appearance.density")}
        description={t("appearance.density_body")}
        value={density}
        options={[
          ["comfortable", t("appearance.comfortable")],
          ["compact", t("appearance.compact")],
        ]}
        onChange={(v) => {
          setDensity(v);
          setDensityState(v);
        }}
      />
      <Choice
        label={t("appearance.locale")}
        description={t("appearance.locale_body")}
        value="en"
        options={[["en", "English"]]}
        onChange={() => {}}
      />
    </SettingsPage>
  );
}
