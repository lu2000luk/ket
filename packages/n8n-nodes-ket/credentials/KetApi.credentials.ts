import type {
  IAuthenticateGeneric,
  ICredentialTestRequest,
  ICredentialType,
  Icon,
  INodeProperties,
} from "n8n-workflow";

export class KetApi implements ICredentialType {
  name = "ketApi";

  displayName = "Ket API";

  icon: Icon = { light: "file:../icons/ket.svg", dark: "file:../icons/ket.dark.svg" };

  documentationUrl =
    "https://github.com/lu2000luk/ket/blob/master/docs/admin/integrations/n8n.md#the-ket-nodes";

  properties: INodeProperties[] = [
    {
      displayName: "Ket URL",
      name: "url",
      type: "string",
      default: "",
      required: true,
      placeholder: "e.g. https://ket.example.com",
    },
    {
      displayName: "API Key",
      name: "apiKey",
      type: "string",
      typeOptions: { password: true },
      default: "",
      required: true,
      description: "A secret key (ket_sk_) or service account token (ket_sat_) of Ket",
    },
    {
      displayName: "Organization ID",
      name: "orgId",
      type: "string",
      default: "",
      required: true,
      placeholder: "e.g. org_...",
    },
    {
      displayName: "Project ID",
      name: "projectId",
      type: "string",
      default: "",
      required: true,
      placeholder: "e.g. prj_...",
    },
    {
      displayName: "Environment ID",
      name: "envId",
      type: "string",
      default: "",
      required: true,
      placeholder: "e.g. env_...",
    },
    {
      displayName: "Signing Secret",
      name: "signingSecret",
      type: "string",
      typeOptions: { password: true },
      default: "",
      description:
        "Only for the Ket Trigger: 16 characters or more, the same as in the n8n integration of Ket",
    },
  ];

  authenticate: IAuthenticateGeneric = {
    type: "generic",
    properties: { headers: { Authorization: "=Bearer {{$credentials.apiKey}}" } },
  };

  test: ICredentialTestRequest = {
    request: {
      baseURL: '={{$credentials.url.replace(/\\/+$/, "")}}',
      url: "=/api/v1/environments/{{$credentials.envId}}",
      method: "GET",
    },
  };
}
