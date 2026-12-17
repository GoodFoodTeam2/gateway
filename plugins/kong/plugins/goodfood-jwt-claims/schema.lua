-- Configuration du plugin goodfood-jwt-claims (voir handler.lua).
local typedefs = require "kong.db.schema.typedefs"

return {
  name = "goodfood-jwt-claims",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- Audience attendue (claim aud), fixée par le service Auth.
          { audience = { type = "string", required = true } },
          -- Claim qui porte le rôle de l'utilisateur.
          { role_claim = { type = "string", required = true, default = "role" } },
          -- Rôles autorisés. Vide : tout utilisateur authentifié est accepté.
          { allowed_roles = {
              type = "set",
              elements = { type = "string" },
              required = true,
              default = {},
          } },
          -- En-tête interne à Kong qui reçoit l'identifiant de l'utilisateur (claim sub),
          -- pour la limite de débit par utilisateur (rate-limiting, limit_by: header).
          { user_id_header = typedefs.header_name {
              required = true,
              default = "X-GoodFood-User-Id",
          } },
        },
    } },
  },
}
