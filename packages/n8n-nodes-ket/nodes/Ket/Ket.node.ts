import { type INodeType, type INodeTypeDescription, NodeConnectionTypes } from "n8n-workflow";
import { properties } from "./properties.gen";

export class Ket implements INodeType {
  description: INodeTypeDescription = {
    displayName: "Ket",
    name: "ket",
    icon: { light: "file:../../icons/ket.svg", dark: "file:../../icons/ket.dark.svg" },
    group: ["transform"],
    version: 1,
    subtitle: '={{ $parameter["operation"] + ": " + $parameter["resource"] }}',
    description:
      "Capture events and work with users, flags, incidents, scripts and insights in Ket",
    defaults: { name: "Ket" },
    usableAsTool: true,
    inputs: [NodeConnectionTypes.Main],
    outputs: [NodeConnectionTypes.Main],
    credentials: [{ name: "ketApi", required: true }],
    requestDefaults: {
      baseURL: '={{ $credentials.url.replace(/\\/+$/, "") }}',
      headers: { Accept: "application/json", "Content-Type": "application/json" },
    },
    properties,
  };
}
