import { createFileRoute } from "@tanstack/react-router";
import { useState } from "react";
import { PageHeader } from "@/components/page";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
import { Label } from "@/components/ui/label";
import { Radio, RadioGroup } from "@/components/ui/radio-group";
import { t } from "@/lib/i18n";
import { type Density, getDensity, getTheme, setDensity, setTheme, type Theme } from "@/lib/theme";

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
  options: [T, string][];
  onChange: (v: T) => void;
}) {
  return (
    <Card>
      <CardHeader>
        <CardTitle>{label}</CardTitle>
        <CardDescription>{description}</CardDescription>
      </CardHeader>
      <CardPanel>
        <RadioGroup aria-label={label} value={value} onValueChange={(v) => onChange(v as T)}>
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
  return (
    <>
      <PageHeader title={t("account.appearance")} />
      <Choice
        label={t("appearance.theme")}
        description={t("appearance.theme_body")}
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
    </>
  );
}
