// The picker's Upload tab (owner item 3n): a PNG, SVG or WebP up to 256 KB (chosen, dropped or pasted), sent to the
// update Op as base64; the server sanitizes SVGs and stores the file content-addressed. Recent uploads come first.
import { ImageUp } from "lucide-react";
import { useRef, useState } from "react";
import { Button } from "@/components/ui/button";
import { t } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { type IconInput, type IconSpec, imageSrc } from "./entity-icon";

export const MAX_UPLOAD = 262_144;
const TYPES = ["image/png", "image/svg+xml", "image/webp"];

/** The base64 of an image file, or the message why it is refused. */
export async function readIcon(file: File): Promise<{ data: string } | { error: string }> {
  if (!TYPES.includes(file.type)) return { error: t("icons.upload_type", { name: file.name }) };
  if (file.size > MAX_UPLOAD) return { error: t("icons.upload_too_large", { name: file.name }) };
  const bytes = new Uint8Array(await file.arrayBuffer());
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000)
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return { data: btoa(bin) };
}

export function UploadTab({
  recent,
  onPick,
}: {
  recent: IconSpec[];
  onPick: (icon: IconInput) => void;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [error, setError] = useState<string | null>(null);
  const [over, setOver] = useState(false);
  const take = async (file: File | undefined | null) => {
    if (!file) return;
    const r = await readIcon(file);
    if ("error" in r) setError(r.error);
    else onPick({ type: "image", data: r.data });
  };
  const images = recent.filter((r) => r.type === "image");
  return (
    <div
      className="flex h-[22.5rem] flex-col gap-3 px-2 pb-2"
      onPaste={(e) => void take(e.clipboardData.files[0])}
    >
      {/* biome-ignore lint/a11y/noStaticElementInteractions: a drop zone around the button */}
      <div
        onDragOver={(e) => {
          e.preventDefault();
          setOver(true);
        }}
        onDragLeave={() => setOver(false)}
        onDrop={(e) => {
          e.preventDefault();
          setOver(false);
          void take(e.dataTransfer.files[0]);
        }}
        className={cn(
          "flex flex-1 flex-col items-center justify-center gap-3 rounded-xl border p-4 text-center",
          over && "border-ring bg-brand-subtle",
        )}
      >
        <ImageUp aria-hidden className="size-5 text-muted-foreground" />
        <Button variant="outline" autoFocus onClick={() => input.current?.click()}>
          {t("icons.upload_choose")}
        </Button>
        <p className="max-w-64 text-meta text-muted-foreground">{t("icons.upload_hint")}</p>
        {error && (
          <p role="alert" className="text-destructive-foreground text-meta">
            {error}
          </p>
        )}
        <input
          ref={input}
          type="file"
          hidden
          data-testid="icon-upload-input"
          accept={TYPES.join(",")}
          onChange={(e) => {
            void take(e.target.files?.[0]);
            e.target.value = "";
          }}
        />
      </div>
      {images.length > 0 && (
        <div className="flex flex-col gap-1">
          <span className="px-1 font-medium text-muted-foreground text-xs">
            {t("icons.recent")}
          </span>
          <div className="flex flex-wrap gap-1">
            {images.map((r, i) => (
              <button
                key={r.value}
                type="button"
                aria-label={`${t("icons.recent")} ${i + 1}`}
                onClick={() => onPick(r)}
                className="flex size-8 items-center justify-center rounded-md outline-none hover:bg-accent focus-visible:ring-2 focus-visible:ring-ring"
              >
                <img alt="" src={imageSrc(r.value)} className="size-6 rounded-sm object-cover" />
              </button>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
