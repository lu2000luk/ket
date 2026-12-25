import { createPiece } from "@activepieces/pieces-framework";
import { PieceCategory } from "@activepieces/shared";
import { actions } from "./lib/actions";
import { ketAuth } from "./lib/client";
import { hookFired } from "./lib/trigger";

export const ket = createPiece({
  displayName: "Ket",
  description: "Product analytics, feature flags and scripts",
  auth: ketAuth,
  minimumSupportedRelease: "0.82.0",
  logoUrl:
    "https://raw.githubusercontent.com/lu2000luk/ket/master/packages/n8n-nodes-ket/icons/ket.svg",
  authors: ["lu2000luk"],
  categories: [PieceCategory.BUSINESS_INTELLIGENCE, PieceCategory.DEVELOPER_TOOLS],
  actions,
  triggers: [hookFired],
});
