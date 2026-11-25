import { createFileRoute } from "@tanstack/react-router";
import { type ReactNode, useState } from "react";
import { PageHeader } from "@/components/page";
import { Card, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { t } from "@/lib/i18n";
import {
  ACCENTS,
  type Accent,
  BASES,
  type Base,
  type Density,
  getAccent,
  getBase,
  getDensity,
  getTheme,
  SWATCH,
  setAccent,
  setBase,
  setDensity,
  setTheme,
  type Theme,
} from "@/lib/theme";

export const Route = createFileRoute("/account/appearance")({ component: Appearance });

function Choice<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: [T, ReactNode][];
  onChange: (v: T) => void;
}) {
  return (
    <Card>
      <CardHeader>
        <CardTitle>{label}</CardTitle>
      </CardHeader>
      <CardPanel>
        <RadioGroup
          aria-label={label}
          value={value}
          onValueChange={(v) => onChange(v as T)}
          className="grid grid-cols-[repeat(auto-fill,minmax(8rem,1fr))] gap-x-4 gap-y-2"
        >
          {options.map(([v, text]) => (
            <Label key={v} className="flex items-center gap-2">
              <Radio value={v} />
              {text}
            </Label>
          ))}
        </RadioGroup>
      </CardPanel>
    </Card>
  );
}

function Appearance() {
  const [theme, setThemeState] = useState<Theme>(getTheme);
  const [density, setDensityState] = useState<Density>(getDensity);
  const [base, setBaseState] = useState<Base>(getBase);
  const [accent, setAccentState] = useState<Accent>(getAccent);
  return (
    <>
      <PageHeader title={t("account.appearance")} />
      <Choice
        label={t("appearance.theme")}
        value={theme}
        options={[
          ["light", t("appearance.light")],
          ["dark", t("appearance.dark")],
          ["system", t("appearance.system")],
        ]}
        onChange={(v) => {
          setTheme(v);
          setThemeState(v);
        }}
      />
      <Choice
        label={t("appearance.base")}
        value={base}
        options={BASES.map((b) => [b, t(`appearance.base_${b}`)])}
        onChange={(v) => {
          setBase(v);
          setBaseState(v);
        }}
      />
      <Choice
        label={t("appearance.accent")}
        value={accent}
        options={ACCENTS.map((a) => [
          a,
          <span key={a} className="flex items-center gap-2" data-accent-swatch={a}>
            <span aria-hidden className="size-3 rounded-full" style={{ background: SWATCH[a] }} />
            {t(`appearance.accent_${a}`)}
          </span>,
        ])}
        onChange={(v) => {
          setAccent(v);
          setAccentState(v);
        }}
      />
      <Choice
        label={t("appearance.density")}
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
    </>
  );
}
