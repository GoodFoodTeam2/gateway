-- Plugin GoodFood : contrôle des claims d'un jeton déjà vérifié par le plugin jwt de Kong.
--
-- Le plugin jwt (open source) vérifie la signature, l'émetteur (iss) et l'expiration (exp,
-- nbf), mais ni l'audience ni le rôle. Ce plugin s'exécute juste après lui et :
--   1. refuse (401) un jeton sans l'audience attendue ou sans sujet (sub) ;
--   2. refuse (403) un rôle absent de allowed_roles, quand la liste n'est pas vide ;
--   3. écrit le sujet dans un en-tête interne (user_id_header), lu ensuite par rate-limiting
--      pour une limite par utilisateur. L'en-tête est retiré avant de transmettre la requête
--      au microservice (request-transformer global, kong.yml).
--
-- Ordre d'exécution (priorités) : jwt (1450) -> ce plugin (1100) -> rate-limiting (910)
-- -> request-transformer (801). Un jeton invalide reçoit donc un 401 avant toute vérification
-- du rôle, et un utilisateur refusé ne consomme pas la limite de débit.
--
-- Il ne remplace pas les contrôles des microservices (données d'un client, restaurant d'un
-- franchisé), qui vérifient toujours le jeton eux-mêmes.

local cjson = require "cjson.safe"
local decode_base64url = require("ngx.base64").decode_base64url

local GoodFoodJwtClaims = {
  PRIORITY = 1100,
  VERSION = "1.0.0",
}

-- Claims du jeton (déjà vérifié par le plugin jwt), ou nil si illisible.
local function read_claims(token)
  local encoded = type(token) == "string" and token:match("^[^.]+%.([^.]+)%.[^.]*$")
  if not encoded then
    return nil
  end
  local claims = cjson.decode(decode_base64url(encoded) or "")
  if type(claims) ~= "table" then
    return nil
  end
  return claims
end

-- aud peut être une chaîne ou une liste de chaînes (RFC 7519).
local function has_audience(aud, expected)
  if aud == expected then
    return true
  end
  if type(aud) == "table" then
    for _, value in ipairs(aud) do
      if value == expected then
        return true
      end
    end
  end
  return false
end

local function is_allowed(role, allowed_roles)
  for _, allowed in ipairs(allowed_roles) do
    if role == allowed then
      return true
    end
  end
  return false
end

function GoodFoodJwtClaims:access(conf)
  -- Jeton conservé par le plugin jwt une fois la signature vérifiée. Absent : le plugin jwt
  -- n'est pas configuré sur la route (erreur de configuration), on refuse.
  local claims = read_claims(kong.ctx.shared.authenticated_jwt_token)
  if not claims then
    return kong.response.error(401, "Unauthorized")
  end

  if not has_audience(claims.aud, conf.audience) then
    return kong.response.error(401, "Invalid audience")
  end

  local subject = claims.sub
  if type(subject) ~= "string" or subject == "" then
    return kong.response.error(401, "Invalid subject")
  end

  if #conf.allowed_roles > 0 and not is_allowed(claims[conf.role_claim], conf.allowed_roles) then
    return kong.response.error(403, "Forbidden")
  end

  -- Remplace toute valeur envoyée par le client.
  kong.service.request.set_header(conf.user_id_header, subject)
end

return GoodFoodJwtClaims
