import {
  type DataSourceInstanceSettings,
  DataSourceVariableSupport,
  type ScopedVars,
} from "@grafana/data";
import { DataSourceWithBackend } from "@grafana/runtime";
import {
  EXAMPLE_KETQL,
  type Insight,
  type KetOptions,
  type KetQuery,
  type Schema,
} from "./types.ts";
import { interpolate } from "./variables.ts";

/** Dashboard variables are filled by the same queries: the first text column (or `text` and `value`) lists them. */
class Variables extends DataSourceVariableSupport<KetDataSource> {}

export class KetDataSource extends DataSourceWithBackend<KetQuery, KetOptions> {
  annotations = {
    getDefaultQuery: (): Partial<KetQuery> => ({ queryType: "annotations" }),
  };
  private loadedSchema?: Promise<Schema>;

  constructor(settings: DataSourceInstanceSettings<KetOptions>) {
    super(settings);
    this.variables = new Variables();
  }

  getDefaultQuery(): Partial<KetQuery> {
    return { queryType: "insight", format: "time_series", ketql: EXAMPLE_KETQL };
  }

  /** A half-written query is not sent. */
  filterQuery(q: KetQuery): boolean {
    if (q.queryType === "annotations") return true;
    return q.queryType === "ketql" ? !!q.ketql?.trim() : !!q.insightId;
  }

  applyTemplateVariables(q: KetQuery, scoped: ScopedVars): KetQuery {
    return interpolate(q, scoped);
  }

  insights(search: string): Promise<Insight[]> {
    return this.getResource("insights", { q: search });
  }

  /** The views, columns and properties KetQL completion offers; asked for once, again after a failure. */
  schema(): Promise<Schema> {
    this.loadedSchema ??= this.getResource<Schema>("schema").catch((e) => {
      this.loadedSchema = undefined;
      throw e;
    });
    return this.loadedSchema;
  }
}
