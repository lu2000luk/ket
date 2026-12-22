import { DataSourcePlugin } from "@grafana/data";
import { ConfigEditor } from "./ConfigEditor.tsx";
import { KetDataSource } from "./datasource.ts";
import { QueryEditor } from "./QueryEditor.tsx";
import type { KetOptions, KetQuery, KetSecrets } from "./types.ts";

export const plugin = new DataSourcePlugin<KetDataSource, KetQuery, KetOptions, KetSecrets>(
  KetDataSource,
)
  .setConfigEditor(ConfigEditor)
  .setQueryEditor(QueryEditor);
