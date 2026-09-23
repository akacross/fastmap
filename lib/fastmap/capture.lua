-- Compatibility name for the shared reconnect-safe gangzone pool reader.
local gangzones = require('akacross.gangzones')
return { _VERSION = '0.2.0', refreshGangZonePool = gangzones.refresh }
