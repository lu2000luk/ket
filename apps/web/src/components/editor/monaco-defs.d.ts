// Monaco's Monarch definition of TypeScript (no .d.ts ships with it): the template editor's TSX highlighting.
declare module "monaco-editor/languages/definitions/typescript/typescript.js" {
  import type { languages } from "monaco-editor";
  export const conf: languages.LanguageConfiguration;
  export const language: languages.IMonarchLanguage;
}
