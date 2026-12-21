-- ============================================================
--  Run Tracker for Balatro
--  Registra seed + resultado al terminar cada partida y lo
--  envia por HTTPS a un endpoint propio.
--  Requiere: Lovely Injector + Steamodded 1.x
--
--  Copyright (C) 2026 TimelessC1
--
--  This program is free software: you can redistribute it and/or
--  modify it under the terms of the GNU General Public License as
--  published by the Free Software Foundation, either version 3 of
--  the License, or (at your option) any later version.
--
--  This program is distributed in the hope that it will be useful,
--  but WITHOUT ANY WARRANTY; without even the implied warranty of
--  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
--  GNU General Public License for more details.
--
--  You should have received a copy of the GNU General Public License
--  along with this program. If not, see <https://www.gnu.org/licenses/>.
-- ============================================================

local MOD = SMODS.current_mod
local PENDING_FILE = "run_tracker_pending.jsonl"
local LOG_FILE     = "run_tracker_log.jsonl"
local TXT_FILE     = "run_tracker_results.txt"

--------------------------------------------------------------
-- Configuracion
--------------------------------------------------------------

-- Valores por defecto. settings.lua los pisa, pero el mod tiene que funcionar
-- aunque ese fichero no exista: un mod publico no puede depender de que el
-- que lo instala edite nada.
local CFG = {
    enabled = true,
    -- Servidor publico. Es una URL, no un secreto.
    endpoint = "https://balatro-run-tracker.timelessc.workers.dev/run",
    -- El servidor publico no pide token. Solo hace falta si montas el tuyo
    -- propio con INGEST_TOKEN configurado.
    token = "",
    player_name = "",
    always_log_local = true,
    write_txt = true,
    -- Desactivado a proposito: por defecto no se manda el SteamID de nadie.
    -- Para distinguir jugadores ya esta user_code, que es un hash.
    send_steam_id = false,
    include_jokers = true,
    track_joker_values = true,
    only_vanilla_jokers = true,
    -- Las partidas con mazos de otros mods se guardan en local pero no se suben.
    only_vanilla_decks = true,
    -- Contar de donde sale y a donde va el dinero de cada partida.
    track_money = true,
    -- Apuntar cada joker que pasa por tu fila y cuantas rondas se queda.
    track_joker_history = true,
    -- Apuntar, ronda a ronda, lo que pedia la ciega y lo que sacaste.
    track_rounds = true,
    -- Apuntar los vales que canjeas, en orden.
    track_vouchers = true,
    -- Cuantas Wheel of Fortune usaste, cuantas acertaron y que edicion salio.
    track_wheels = true,
    -- Nivel y veces jugada de cada mano de poker. Es una sola lectura de
    -- G.GAME.hands al cerrar la partida: el juego ya lleva la cuenta, aqui
    -- no se cuenta nada durante la run.
    track_hands = true,
    -- El mazo al terminar, carta por carta, y lo que hicieron las de cristal
    -- y las de la suerte. Casi todo es una lectura al cerrar: el juego ya
    -- cuenta las veces que se jugo cada carta (base.times_played). Lo unico
    -- que hay que vigilar durante la partida son los disparos de las lucky,
    -- que no quedan apuntados en ningun sitio.
    track_deck = true,
    retry_pending_on_boot = true,
    debug = false,
}

local SETTINGS_LOADED = false
do
    local ok, chunk = pcall(SMODS.load_file, "settings.lua", MOD and MOD.id)
    if ok and type(chunk) == "function" then
        local ok2, user = pcall(chunk)
        if ok2 and type(user) == "table" then
            for k, v in pairs(user) do CFG[k] = v end
            SETTINGS_LOADED = true
        end
    end
end

-- Un endpoint sin configurar no debe intentar enviarse ni llenar la cola de
-- pendientes: se trata como modo local y se avisa.
local ENDPOINT_WARNING = nil
if type(CFG.endpoint) ~= "string" then
    CFG.endpoint = ""
-- Cualquier resto de la plantilla (TU-CUENTA, TU-WORKER, REEMPLAZA...) cuenta
-- como endpoint sin configurar: en mayusculas y con guion no aparece en una
-- URL de verdad.
elseif CFG.endpoint:find("TU%-") or CFG.endpoint:find("REEMPLAZA")
       or CFG.endpoint:find("EJEMPLO") or CFG.endpoint:find("XXXX") then
    ENDPOINT_WARNING = "endpoint is still the example one; working in local mode"
    CFG.endpoint = ""
elseif CFG.endpoint ~= "" and not CFG.endpoint:match("^https?://") then
    ENDPOINT_WARNING = "endpoint does not start with http:// or https://; working in local mode"
    CFG.endpoint = ""
end

local function log(msg, level)
    if level == "debug" and not CFG.debug then return end
    pcall(sendInfoMessage, "[RunTracker] " .. tostring(msg), "RunTracker")
end

--------------------------------------------------------------
-- Codificador JSON minimo (sin dependencias)
--------------------------------------------------------------

local ARRAY_MT = { __jsonarray = true }
local function array(t) return setmetatable(t or {}, ARRAY_MT) end

local ESCAPES = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n',
    ['\r'] = '\\r', ['\t'] = '\\t', ['\b'] = '\\b', ['\f'] = '\\f',
}

local function esc_str(s)
    return (s:gsub('[%c"\\]', function(c)
        return ESCAPES[c] or string.format('\\u%04x', c:byte())
    end))
end

--- Un numero, en texto, para el JSON.
---
--- Los enteros van con "%.0f" y no con "%d" a proposito. El "%d" de LuaJIT
--- pasa el double por un entero de 32 bits, asi que cualquier puntuacion por
--- encima de 4 294 967 296 daba la vuelta: una ronda de 17 008 070 538 681
--- llego a la web como 46 521, que es justo ese numero modulo 2^32. El "%.0f"
--- formatea el double tal cual y aguanta hasta 2^53 sin perder un digito.
local function enc_number(n)
    if n ~= n or n == math.huge or n == -math.huge then return "null" end
    if n % 1 == 0 and math.abs(n) < 9007199254740992 then
        return string.format("%.0f", n)
    end
    return string.format("%.14g", n)
end

local encode
encode = function(v, depth)
    depth = (depth or 0) + 1
    if depth > 12 then return "null" end
    local t = type(v)
    if v == nil then
        return "null"
    elseif t == "boolean" then
        return v and "true" or "false"
    elseif t == "number" then
        return enc_number(v)
    elseif t == "string" then
        return '"' .. esc_str(v) .. '"'
    elseif t == "table" then
        local mt = getmetatable(v)
        local is_array = (mt and mt.__jsonarray) and true or false
        if not is_array and #v > 0 then
            is_array = true
            for k in pairs(v) do
                if type(k) ~= "number" then is_array = false break end
            end
        end
        if is_array then
            local out = {}
            for i = 1, #v do out[#out + 1] = encode(v[i], depth) end
            return "[" .. table.concat(out, ",") .. "]"
        end
        local out = {}
        for k, val in pairs(v) do
            if type(k) == "string" and val ~= nil then
                out[#out + 1] = '"' .. esc_str(k) .. '":' .. encode(val, depth)
            end
        end
        return "{" .. table.concat(out, ",") .. "}"
    end
    return "null"
end

--------------------------------------------------------------
-- Helpers defensivos: nada aqui debe poder crashear el juego
--------------------------------------------------------------

local function try(fn, default)
    local ok, res = pcall(fn)
    if ok and res ~= nil then return res end
    return default
end

-- Talisman y otros mods convierten los numeros grandes en tablas.
local function num(v)
    if type(v) == "number" then return v end
    if v == nil then return nil end
    local ok, s = pcall(tostring, v)
    return ok and s or nil
end

--------------------------------------------------------------
-- De donde sale y a donde va el dinero
--------------------------------------------------------------

-- No hay que adivinar el origen: el propio juego reparte el cobro de fin de
-- ronda por categorias. Todas las filas que ves en el cash out pasan por
-- add_round_eval_row({name = ..., dollars = ...}) y ese name es la categoria
-- (blind, interest, hands, discards, joker, tag...).
--
-- Lo de fuera del cash out se coge en su sitio: ventas, compras y rerolls.
--
-- Y ease_dollars() es el paso obligado de CUALQUIER cambio de dinero, asi que
-- de ahi sale el total real. Restandole las categorias queda un resto sin
-- clasificar: si sale 0, la atribucion esta completa; si no, es que hay una
-- fuente que no contemplamos. Prefiero publicar ese resto a fingir que no
-- existe.
-- Los contadores viven DENTRO de G.GAME, no en una variable del mod.
--
-- save_run() guarda la partida con GAME = G.GAME entero (misc_functions.lua
-- :1611), asi que todo lo que cuelgue de ahi se guarda y se recupera solo. Si
-- se guardaran aparte, cerrar el juego a mitad de una partida y continuarla
-- despues perderia todo el dinero contado hasta ese momento: la partida
-- subiria con earned = 0 y solo lo que pasara despues de cargar.
--
-- Una partida nueva trae G.GAME limpio, asi que la tabla se crea vacia sola.
local function mny()
    local g = G.GAME
    if type(g) ~= "table" then return nil end
    local t = g.runtrk_money
    if type(t) ~= "table" then
        t = { earned = 0, spent = 0, rerolls = 0, from = {}, spent_on = {} }
        g.runtrk_money = t
    end
    -- Un guardado viejo puede no traerla entera, y recursive_table_cull se
    -- lleva por delante las tablas vacias.
    t.earned  = tonumber(t.earned)  or 0
    t.spent   = tonumber(t.spent)   or 0
    t.rerolls = tonumber(t.rerolls) or 0
    if type(t.from)     ~= "table" then t.from = {} end
    if type(t.spent_on) ~= "table" then t.spent_on = {} end
    return t
end

-- Hay cobros que no devuelven el dinero en su efecto: llaman a ease_dollars
-- directamente desde dentro. Los jokers Matador, Trading Card, Mail-In Rebate,
-- Faceless Joker y To Do List lo hacen dentro de Card:calculate_joker, y los
-- consumibles The Hermit, Temperance e Immolate dentro de Card:use_consumeable.
-- Como no hay nada en el importe que diga de donde viene, se marca quien tiene
-- el turno mientras dura la llamada y ease_dollars mira esa marca.
local money_ctx = nil
-- Contexto solo para el gasto. Hace falta aparte porque dentro de un descarte
-- tambien COBRAN jokers (Faceless Joker, Mail-In Rebate, Trading Card): si se
-- usara la misma marca para las dos direcciones, ese ingreso se etiquetaria
-- como coste de descarte.
local money_ctx_spend = nil

-- Ultimo recurso para un pago que llega sin marca de contexto: de que fichero
-- del juego viene la llamada. El closure vive en el fichero donde se escribio,
-- asi que esto funciona igual aunque se ejecute tres segundos despues.
--
-- Solo valen los ficheros que hacen UNA cosa. card.lua estuvo aqui como
-- "consumables" y era falso: ahi dentro estan tambien Card:calculate_joker
-- (Faceless Joker), Card:sell_card y Card:open, asi que todo lo que se pagara
-- con retraso desde card.lua acababa contado como consumible. Ahora los pagos
-- diferidos se llevan su marca puesta (ver el envoltorio de Event mas abajo),
-- y lo que siga sin marca es mas honesto que salga en "other".
local SOURCE_CATS = {
    ["tag.lua"]   = "tag",          -- Skip, Garbage, Handy, Economy
    ["blind.lua"] = "boss",         -- The Ox
}

--- Categoria segun quien llamo a ease_dollars. Nivel 3: esta funcion, el
--- envoltorio de ease_dollars, y el que lo llamo de verdad.
local function caller_category()
    if type(debug) ~= "table" or type(debug.getinfo) ~= "function" then return nil end
    -- Sin pcall: envolverlo mete un nivel mas en la pila y se acaba leyendo
    -- el fichero equivocado. Un nivel que no existe devuelve nil, no error.
    local info = debug.getinfo(3, "S")
    local src = info and info.short_src
    if type(src) ~= "string" then return nil end
    src = src:gsub("\\", "/")
    for file, cat in pairs(SOURCE_CATS) do
        if src:sub(-#file) == file then return cat end
    end
    return nil
end

local function money_add(bucket, key, amount)
    if type(amount) ~= "number" or amount ~= amount or amount == 0 then return end
    if amount == math.huge or amount == -math.huge then return end
    local m = mny(); if not m then return end
    local t = m[bucket]
    t[key] = (t[key] or 0) + amount
end

--- Encaja un desglose dentro de su total.
---
--- Hace falta porque las dos mitades no se miden igual. El TOTAL sale de
--- ease_dollars, que es el paso obligado de cualquier cambio de dinero y por
--- tanto no se equivoca. Las CATEGORIAS salen de cuatro sitios mas, que
--- apuntan dinero sin pasar por el total: las filas del cash out, el sello
--- dorado, las cartas de la suerte y lo que paga un joker al puntuar.
---
--- Esos cuatro pueden dispararse mas veces de lo que se cobra de verdad. El
--- caso claro: lo que paga un joker se apunta en cada llamada a
--- calculate_joker, y eso ocurre una vez por carta puntuada, por joker, por
--- retrigger y por copia de Blueprint. Se vio una derrota en el ante 1 con
--- $8 ganados y $1137 apuntados en "scoring_jokers".
---
--- Antes la diferencia caia entera en "other", que salia NEGATIVO y a veces
--- del tamano de todo lo demas junto, dejando una columna de ingresos que se
--- anulaba sola. Un desglose que no suma el total es peor que uno impreciso.
---
--- Si las partes se pasan POCO, se recortan proporcionalmente hasta cuadrar.
--- El error se reparte entre todas en vez de adivinar cual sobra: aqui no hay
--- forma de saberlo, y castigar a una sola seria inventar.
---
--- Si se pasan MUCHO, el desglose entero se tira. Recortar tambien funciona,
--- pero el resultado enganya: al ser proporcional, la categoria inflada se
--- queda con casi todo. En una partida real de $218 con "lucky_cards" en
--- 6840, el reparto dejaba lucky_cards=212 y blind=1 cuando lo medido de
--- verdad en blind eran 49. Eso ya no es un desglose impreciso, es uno falso,
--- y los totales de arriba solos dicen mas.
local DESCARTE = 1.25   -- pasarse mas de un 25% = tirar el desglose

local function encajar(t, total)
    local suma = 0
    for _, v in pairs(t) do if v > 0 then suma = suma + v end end
    if suma <= total + 0.0001 then return false end   -- no se pasan: nada que hacer

    -- Se apunto dinero donde no se cobro nada, o tanto de mas que repartirlo
    -- seria inventar. No hay desglose que salvar.
    if total <= 0 or suma > total * DESCARTE then
        for k in pairs(t) do t[k] = nil end
        return true
    end

    -- Orden fijo: los mismos numeros tienen que dar siempre el mismo reparto.
    local claves = {}
    for k, v in pairs(t) do if v > 0 then claves[#claves + 1] = k end end
    table.sort(claves)

    -- Se reparte a la baja y despues se coloca el pico que deja el redondeo,
    -- empezando por las que mas cerca estaban de subir. Asi la suma queda
    -- clavada en el total y no a uno o dos de distancia.
    local dado, pico = 0, {}
    for _, k in ipairs(claves) do
        local exacto = t[k] * total / suma
        local v = math.floor(exacto)
        pico[k] = exacto - v
        t[k] = v
        dado = dado + v
    end
    local sobra = math.floor(total + 0.5) - dado
    table.sort(claves, function(a, b)
        if pico[a] ~= pico[b] then return pico[a] > pico[b] end
        return a < b
    end)
    local i = 0
    while sobra > 0 and #claves > 0 do
        local k = claves[(i % #claves) + 1]
        t[k] = t[k] + 1
        sobra = sobra - 1
        i = i + 1
    end

    for k, v in pairs(t) do if v == 0 then t[k] = nil end end
    return true
end

--- Lo que se manda: las categorias que tienen algo, mas el resto.
local function money_summary()
    if not CFG.track_money then return nil end
    local m = mny()
    if not m then return nil end
    if m.earned == 0 and m.spent == 0 then return nil end

    local from = {}
    for k, v in pairs(m.from) do if v ~= 0 then from[k] = v end end
    local spent_on = {}
    for k, v in pairs(m.spent_on) do if v ~= 0 then spent_on[k] = v end end

    -- Total en cero con categorias llenas: lo que falta es el TOTAL, no las
    -- partes.
    --
    -- El caso normal es el contrario —el total manda y las partes se pasan—,
    -- pero aqui no hay nada que se haya pasado: hay un desglose entero contra
    -- un cero. Eso no es una categoria inflada, es el contador del total que
    -- no llego a registrar.
    --
    -- Va ANTES de encajar(), que con total 0 tira el desglose entero
    -- (total <= 0) y perderia el unico dato bueno que queda.
    --
    -- Solo cuando es exactamente cero: un total pequeno pero real si es una
    -- categoria disparada, y ese sigue su camino de siempre.
    --
    -- La MISMA regla esta en arreglarDinero() del Worker, que la aplica a las
    -- partidas ya guardadas. Si se toca una, hay que tocar la otra.
    local earned = m.earned
    if earned == 0 then
        local suma = 0
        for _, v in pairs(from) do if v > 0 then suma = suma + v end end
        if suma > 0 then earned = suma end
    end

    -- Primero cuadrar, despues mirar lo que falta.
    local ajustado = encajar(from, earned)
    if encajar(spent_on, m.spent) then ajustado = true end

    local classified = 0
    for _, v in pairs(from) do classified = classified + v end
    local spent_classified = 0
    for _, v in pairs(spent_on) do spent_classified = spent_classified + v end

    -- Lo que no supimos atribuir. Ya no puede salir negativo: encajar() se
    -- encarga de que las partes nunca pasen del total. El del gasto tambien
    -- hace falta: hay desafios que cobran por descartar, y sin esto no se
    -- veria.
    local rest = earned - classified
    if rest > 0.0001 then from.other = rest end
    local spent_rest = m.spent - spent_classified
    if spent_rest > 0.0001 then spent_on.other = spent_rest end

    return {
        earned   = earned,
        spent    = m.spent,
        rerolls  = m.rerolls,
        from     = next(from) and from or nil,
        spent_on = next(spent_on) and spent_on or nil,
        -- Que el desglose se toco. La web lo dice, para que nadie lea esas
        -- cifras como medidas exactas.
        adjusted = ajustado or nil,
    }
end

--------------------------------------------------------------
-- Solo mazos del juego base
--------------------------------------------------------------

-- Misma idea que con los jokers, pero con otra consecuencia: una partida con
-- un mazo de otro mod SI se guarda en local (txt y jsonl), solo que no se
-- sube. En el ranking no tiene sentido comparar un mazo que los demas no
-- pueden jugar, pero en tu historial si lo quieres.
local VANILLA_DECKS = {}
for _, k in ipairs({
    "b_abandoned", "b_anaglyph", "b_black", "b_blue", "b_challenge",
    "b_checkered", "b_erratic", "b_ghost", "b_green", "b_magic",
    "b_nebula", "b_painted", "b_plasma", "b_red", "b_yellow", "b_zodiac"
}) do VANILLA_DECKS[k] = true end

--- Clave del mazo de la partida. selected_back_key guarda el center entero
--- (game.lua:2087, via get_deck_from_name), no la clave suelta.
local function deck_key()
    local g = G.GAME or {}
    local k = g.selected_back_key
    if type(k) == "table" then k = k.key end
    if type(k) ~= "string" then
        k = try(function() return g.selected_back.effect.center.key end)
    end
    if type(k) ~= "string" then
        -- Ultimo recurso: buscar el center por su nombre.
        local name = try(function() return g.selected_back.name end)
        if name then
            k = try(function()
                for key, v in pairs(G.P_CENTERS) do
                    if v.set == "Back" and v.name == name then return key end
                end
            end)
        end
    end
    return type(k) == "string" and k or nil
end

local function deck_is_vanilla()
    local k = deck_key()
    if not k then return true end        -- si no se puede saber, no se castiga
    return VANILLA_DECKS[k] == true
end

--------------------------------------------------------------
-- Recoleccion de datos de la partida
--------------------------------------------------------------

--------------------------------------------------------------
-- Valores internos de los jokers
--------------------------------------------------------------

-- Claves que el motor de puntuacion lee del efecto devuelto por
-- Card:calculate_joker. Balatro usa la familia *_mod; Steamodded normaliza
-- a los nombres cortos. Se aceptan las dos.
local EFFECT_KEYS = {
    mult_mod  = "mult",    mult   = "mult",    h_mult  = "mult",    t_mult  = "mult",
    chip_mod  = "chips",   chips  = "chips",   h_chips = "chips",   t_chips = "chips",
    Xmult_mod = "x_mult",  x_mult_mod = "x_mult", x_mult = "x_mult",
    Xmult     = "x_mult",  xmult  = "x_mult",  h_x_mult = "x_mult",
    dollars   = "dollars", p_dollars = "dollars", h_dollars = "dollars",
}

local ABILITY_SKIP = {
    order = true, type = true, set = true, name = true, effect = true,
    perish_tally = true,   -- se reporta aparte, junto a los stickers
}

--------------------------------------------------------------
-- Stickers (eternal / perishable / rental)
--------------------------------------------------------------

-- Los stickers viven en card.ability: ability.eternal, ability.perishable,
-- ability.rental. Perishable ademas lleva perish_tally, las rondas que le
-- quedan antes de desactivarse.
--
-- COMBINACIONES POSIBLES. En functions/common_events.lua el juego tira asi:
--
--     if     enable_eternals_in_shop    and poll > 0.7 then eternal
--     elseif enable_perishables_in_shop and poll > 0.4 and poll <= 0.7 then perishable
--     end
--     if enable_rentals_in_shop and pseudorandom('ssjr'..ante) > 0.7 then rental end
--
-- Eternal y perishable comparten UNA tirada con if/elseif: son excluyentes.
-- Rental es un if aparte con tirada propia, asi que se combina con cualquiera
-- de los otros dos (en Gold Stake estan las tres activas).
--   eternal + rental    -> posible
--   perishable + rental -> posible
--   eternal + perishable-> IMPOSIBLE, se avisa en el log si aparece
--
-- Steamodded permite stickers propios y los registra en SMODS.Stickers, asi
-- que se recorre esa tabla cuando existe y se cae a la lista base si no.
local BASE_STICKERS = { "eternal", "perishable", "rental" }

local STICKER_LABEL = {
    eternal    = "eternal",
    perishable = "perish",
    rental     = "rental",
}

--- Orden de referencia para que la linea salga siempre igual.
--- SMODS.Sticker define .order (eternal 1, perishable 2, rental 3); si falta,
--- se ordena alfabeticamente detras de los conocidos.
local STICKER_ORDER = { eternal = 1, perishable = 2, rental = 3 }

local function sticker_keys()
    local list = try(function()
        if type(SMODS) ~= "table" or type(SMODS.Stickers) ~= "table" then return nil end
        local ks, ord = {}, {}
        for k, v in pairs(SMODS.Stickers) do
            if type(k) == "string" then
                ks[#ks + 1] = k
                ord[k] = STICKER_ORDER[k]
                    or (type(v) == "table" and type(v.order) == "number" and 100 + v.order)
                    or 1000
            end
        end
        if #ks == 0 then return nil end
        table.sort(ks, function(a, b)
            if ord[a] ~= ord[b] then return ord[a] < ord[b] end
            return a < b
        end)
        return ks
    end)
    return list or BASE_STICKERS
end

--- Un sticker esta puesto si su entrada en ability no es nil ni false.
--- No se compara con `== true` a proposito: SMODS.Sticker:apply() guarda una
--- tabla de config en vez de un booleano cuando el sticker la define.
local function has_sticker(a, key)
    local v = a[key]
    return v ~= nil and v ~= false
end

--- Devuelve los stickers de una carta:
---   list  -> array de claves activas, p.ej. {"eternal","rental"}
---   flags -> { eternal = true, rental = true }
---   perish_tally -> rondas restantes si es perishable
---   conflict -> true si trae eternal y perishable a la vez (no deberia pasar)
local function collect_stickers(card)
    local a = card.ability
    if type(a) ~= "table" then return nil end

    local list, flags, any = array({}), {}, false
    local function add(key)
        if flags[key] or not has_sticker(a, key) then return end
        list[#list + 1] = key
        flags[key] = true
        any = true
    end

    for _, key in ipairs(sticker_keys()) do add(key) end
    -- Por si un sticker base no esta en SMODS.Stickers en alguna version.
    for _, key in ipairs(BASE_STICKERS) do add(key) end
    if not any then return nil end

    local tally = nil
    if flags.perishable and type(a.perish_tally) == "number"
       and a.perish_tally == a.perish_tally then
        tally = a.perish_tally
    end

    -- eternal + rental y perishable + rental son legitimas; eternal +
    -- perishable no puede salir del juego base. Si se da, se reporta tal cual
    -- (no se inventa nada) pero queda marcado para poder investigarlo.
    local conflict = (flags.eternal and flags.perishable) or nil
    return list, flags, tally, conflict
end

--- Un joker apagado PARA SIEMPRE, que es el unico apagado que vale la pena
--- anotar en una partida terminada.
---
--- En Balatro `card.debuff` se pone por dos motivos muy distintos:
---
---   * El perecedero se le acabo. En card.lua, calculate_perishable() baja
---     perish_tally cada ronda y al llegar a cero llama a set_debuff(); y
---     set_debuff() empieza con "si es perecedero y el contador esta a cero,
---     queda apagado" y se va, ignorando lo que le pidan. O sea: una vez
---     apagado por esto, no hay vuelta atras en toda la partida.
---
---   * Una ciega jefe. Crimson Heart apaga un joker al azar en cada mano y
---     DESAPAGA los demas (blind.lua: recorre G.jokers.cards llamando
---     set_debuff(false) y luego elige uno nuevo). Es decir, va rotando: el
---     que este apagado al acabar la partida es casualidad de la ultima mano,
---     no algo que pasara en la partida.
---
--- Por eso se mira el perecedero y no `card.debuff`: lo primero describe la
--- partida, lo segundo describe el instante en que se guardo.
local function debuffed_for_good(card)
    local a = card and card.ability
    if type(a) ~= "table" then return false end
    if not a.perishable then return false end
    local t = a.perish_tally
    -- Comparar un numero consigo mismo descarta NaN, que no es imposible si
    -- otro mod anda tocando el contador.
    return type(t) == "number" and t == t and t <= 0
end

--- "[eternal] [perish 2] [rental]" para la linea del txt.
local function stickers_desc(j)
    local list = j and j.stickers
    if not list or #list == 0 then return "" end
    local out = {}
    for _, key in ipairs(list) do
        local label = STICKER_LABEL[key] or tostring(key)
        if key == "perishable" and j.perish_tally then
            label = label .. " " .. tostring(j.perish_tally)
        end
        out[#out + 1] = "[" .. label .. "]"
    end
    -- Y si se le acabo el perecedero, que quede dicho tambien en el txt y no
    -- solo en el jsonl: "[perish 0]" es un contador a cero, y "[disabled]" es
    -- lo que de verdad paso. La palabra es la del juego (k_disabled_ex).
    if j.debuffed then out[#out + 1] = "[disabled]" end
    return " " .. table.concat(out, " ")
end

--------------------------------------------------------------
-- Los vales canjeados
--------------------------------------------------------------
--
-- El juego ya lleva una lista, G.GAME.used_vouchers, pero no sirve para esto
-- por dos razones: es un conjunto, sin orden ni ante, y mete tambien los que
-- REGALA el mazo (back.lua:227 y :289 la escriben directamente). El Zodiac
-- Deck, por ejemplo, arranca con tres puestos, y esos no los compraste.
--
-- Asi que se apunta al canjear. Card:redeem() es el paso obligado de los que
-- eliges tu —la tienda y el Voucher Tag— y no lo pisan los del mazo, que
-- escriben la tabla sin pasar por ahi.

local function vhist()
    local g = G.GAME
    if type(g) ~= "table" then return nil end
    local t = g.runtrk_vouchers
    if type(t) ~= "table" then
        t = { list = {} }
        g.runtrk_vouchers = t
    end
    if type(t.list) ~= "table" then t.list = {} end
    return t
end

--- Apunta un vale. Se llama desde el envoltorio de Card:redeem, antes de
--- dejarlo pasar: shop_voucher y from_tag son banderas de la carta y el propio
--- redeem las usa y las limpia (card.lua:2153-2154).
local function note_voucher(card)
    if not CFG.track_vouchers then return end
    if try(function() return card.ability.set end) ~= "Voucher" then return end
    local t = vhist(); if not t then return end
    for _, e in ipairs(t.list) do
        -- Un vale no se puede canjear dos veces, pero si el evento se
        -- reintentara no se duplica.
        if e.key and e.key == card.config.center_key then return end
    end
    t.list[#t.list + 1] = {
        key  = try(function() return card.config.center_key end),
        name = try(function() return card.ability.name end),
        ante = tonumber(try(function() return G.GAME.round_resets.ante end)),
        from = try(function() return card.from_tag end) and "tag" or "shop",
    }
end

--- Lo que se manda, en el orden en que los canjeaste.
local function voucher_history()
    if not CFG.track_vouchers then return nil end
    local t = vhist(); if not t then return nil end
    if #t.list == 0 then return nil end
    local out = {}
    for _, e in ipairs(t.list) do
        if e.key or e.name then
            out[#out + 1] = { key = e.key, name = e.name, ante = e.ante, from = e.from }
        end
    end
    return #out > 0 and out or nil
end

--------------------------------------------------------------
-- El mazo al terminar, y lo que hicieron cristales y suertudas
--------------------------------------------------------------
--
-- Casi todo sale de una lectura al cerrar la partida. El juego lleva en cada
-- carta base.times_played (state_events.lua lo sube una vez por mano jugada),
-- asi que las veces que se jugo cada carta NO hay que contarlas aqui.
--
-- Quedan dos cosas que el juego no deja apuntadas y hay que mirar al vuelo:
--
--   * Las de cristal que se rompen. Al romperse salen de G.playing_cards, asi
--     que al terminar ya no estan y su historia se perderia. Card:shatter()
--     es el unico sitio por el que pasan todas.
--
--   * Los disparos de las de la suerte. El juego los tira y se olvida: no
--     queda contador de cuantas veces salio el +20 Mult ni el +$20.
--
-- La carta se identifica por sort_id, que el juego le pone al crearla
-- (card.lua: self.sort_id = G.sort_id) y no cambia mientras viva.

-- [sort_id] = { mult = veces, cash = veces, v_mult = 20, v_cash = 20 }
local suertudas = {}
-- Las de cristal que reventaron, con su retrato, porque no llegan al final.
local rotas = {}

--- Identidad visible de una carta: lo justo para volver a dibujarla.
local function retrato(card)
    if type(card) ~= "table" then return nil end
    local base = card.base or {}
    local centro = card.config and card.config.center
    local ed = card.edition
    return {
        id    = num(card.sort_id),
        rank  = base.value,                     -- "King", "10", "Ace"
        suit  = base.suit,                      -- "Hearts"
        -- La clave de la mejora, que es igual en todos los idiomas.
        -- Una carta sin mejorar es m_base; esa no se manda.
        enh   = (centro and centro.key ~= "m_base") and centro.key or nil,
        seal  = card.seal,                      -- "Red" | "Gold" | ...
        ed    = (type(ed) == "table" and ed.type) or nil,
        -- Veces que se jugo. La lleva el juego, no este mod.
        played = num(base.times_played),
    }
end

--- Las lucky de una carta, si llego a tirar el dado alguna vez.
---
--- Se devuelve aunque no haya acertado nunca: cero de veinte es un dato, y
--- antes esa carta desaparecia del recuento como si no hubiera jugado.
local function disparos(id)
    local d = id and suertudas[id]
    if not d then return nil end
    local nm, nc = d.n_mult or 0, d.n_cash or 0
    if (d.mult or 0) == 0 and (d.cash or 0) == 0 and nm == 0 and nc == 0 then
        return nil
    end
    return {
        mult = d.mult ~= 0 and d.mult or nil,
        cash = d.cash ~= 0 and d.cash or nil,
        -- Las tiradas de cada dado, que son el denominador de arriba.
        n_mult = nm ~= 0 and nm or nil,
        n_cash = nc ~= 0 and nc or nil,
        -- Disparos de la carta, y en cuantos cayeron los dos dados. Con esto
        -- se reparten los disparos en cuatro grupos sin que ninguno se cuente
        -- dos veces; ver el comentario de cierra_disparo.
        ev = (d.ev or 0) ~= 0 and d.ev or nil,
        both = (d.ambos or 0) ~= 0 and d.ambos or nil,
        v_mult = d.v_mult, v_cash = d.v_cash,
    }
end

--- El mazo entero al cerrar, mas las de cristal que ya no estan.
---
--- Se manda el mazo completo y no solo las interesantes: con 52 cartas son
--- unos pocos kilobytes y permite ensenar la baraja tal y como quedo. Las
--- rotas van al final, marcadas, porque en G.playing_cards ya no figuran.
local function collect_deck()
    local out = {}

    for _, card in ipairs(G.playing_cards or {}) do
        local r = retrato(card)
        if r then
            r.lucky = disparos(r.id)
            out[#out + 1] = r
        end
    end

    for _, r in ipairs(rotas) do
        local c = {}
        for k, v in pairs(r) do c[k] = v end
        c.broke = true
        c.lucky = disparos(c.id)
        out[#out + 1] = c
    end

    -- El sort_id solo servia para cruzar las dos listas; fuera del juego no
    -- significa nada y ocupa en cada carta.
    for _, c in ipairs(out) do c.id = nil end

    return #out > 0 and out or nil
end

-- Las de cristal que revientan. shatter() es el unico paso comun: lo llama
-- tanto el final de la puntuacion como The Hanged Man.
if CFG.track_deck and type(Card) == "table" and type(Card.shatter) == "function" then
    local shatter_ref = Card.shatter
    function Card:shatter(...)
        pcall(function()
            -- Antes de dejarla pasar: despues la carta esta en camino de
            -- desaparecer y su base podria no seguir ahi.
            local r = retrato(self)
            if r then rotas[#rotas + 1] = r end
        end)
        return shatter_ref(self, ...)
    end
end

-- Los disparos de las de la suerte.
--
-- El juego tira los dos dados en dos sitios distintos (card.lua), y en los dos
-- marca la MISMA bandera, self.lucky_trigger:
--
--   get_chip_mult()   1 de 5   -> +Mult    (ability.mult, 20 de salida)
--   get_p_dollars()   1 de 15  -> +dinero  (ability.p_dollars, 20 de salida)
--
-- Con una sola bandera para los dos no se puede saber cual salto mirandola
-- despues. La forma de separarlos es envolver cada metodo por su lado y, en
-- cada uno, apagar la bandera justo antes de dejar pasar la llamada: si al
-- volver esta encendida, el que la encendio fue ESE metodo.
--
-- Apagarla no puede cambiar la partida: se guarda lo que hubiera y al final se
-- restituye encendida si lo estaba antes O si acaba de saltar. Lucky Cat lee
-- context.other_card.lucky_trigger mas tarde y la sigue viendo igual.
-- SE CUENTAN LAS TIRADAS, NO LAS VECES QUE SE JUGO LA CARTA.
--
-- No son lo mismo en cuanto hay un repetidor. Con Hanging Chad la carta se
-- juega UNA vez y puntua TRES, y el juego tira los dados en cada puntuacion,
-- no en cada jugada: son tres oportunidades de +Mult y tres de +$. Lo mismo
-- con Sock and Buskin, Dusk, Seltzer o Hack.
--
-- Antes el denominador salia de base.times_played, el contador del juego, que
-- cuenta jugadas. Con repetidores se quedaba corto y podia enseñar "3/1":
-- tres aciertos sobre una sola jugada. Aqui se cuenta la tirada donde ocurre,
-- que es justo esta funcion, asi que el numero es exacto y no una cota.
-- El disparo que se esta midiendo ahora mismo, o nil fuera de uno. Se
-- declara aqui arriba a proposito: en Lua un `local` no existe para las
-- funciones de mas arriba, y apunta_lucky lo mira.
local disparo_abierto = nil

local function apunta_lucky(card, clase, valor, salto)
    local id = num(card and card.sort_id)
    if not id then return end
    local d = suertudas[id]
    if not d then
        d = { mult = 0, cash = 0, n_mult = 0, n_cash = 0, ev = 0, ambos = 0 }
        suertudas[id] = d
    end

    -- Lo que salio en ESTE disparo, para saber al cerrarlo si cayeron los
    -- dos dados a la vez. Ver envuelve_eval_card, mas abajo.
    if disparo_abierto then
        disparo_abierto[id] = disparo_abierto[id] or
                              { d = d, mult = false, cash = false }
        if salto then disparo_abierto[id][clase] = true end
    end

    -- La tirada cuenta siempre, salga o no.
    local tiradas = "n_" .. clase
    d[tiradas] = (d[tiradas] or 0) + 1

    if not salto then return end
    d[clase] = (d[clase] or 0) + 1
    -- El valor se guarda una vez: es el mismo en cada disparo de esa carta.
    local campo = "v_" .. clase
    if d[campo] == nil then d[campo] = num(valor) end
end

-- UN DISPARO, NO DOS TIRADAS SUELTAS.
--
-- Los dos dados de una lucky se tiran en el mismo sitio y en el mismo orden:
-- eval_card() llama a get_chip_mult() y, unas lineas despues, a
-- get_p_dollars() (functions/common_events.lua). O sea que eval_card ES el
-- disparo, y envolviendolo se sabe que las dos tiradas son del mismo.
--
-- Hace falta para poder decir cuantas veces cayeron LOS DOS a la vez. Con los
-- totales por carta eso no se puede sacar: 10 de mult y 3 de dinero sobre 50
-- disparos puede ser desde 0 hasta 3 dobles, y restar sin saberlo deja la
-- porcion de "ninguno" corta justo en esos casos.
local function cierra_disparo()
    if not disparo_abierto then return end
    for _, e in pairs(disparo_abierto) do
        e.d.ev = (e.d.ev or 0) + 1
        if e.mult and e.cash then e.d.ambos = (e.d.ambos or 0) + 1 end
    end
    disparo_abierto = nil
end

if CFG.track_deck and type(eval_card) == "function" then
    local eval_ref = eval_card
    -- Anidado no pasa —eval_card no se llama a si misma—, pero si saltara un
    -- error dentro, el disparo se queda abierto y contaria de mas en el
    -- siguiente. Por eso se cierra pase lo que pase.
    function eval_card(card, context)
        local fuera = disparo_abierto
        disparo_abierto = {}
        local ok, a, b, c = pcall(eval_ref, card, context)
        pcall(cierra_disparo)
        disparo_abierto = fuera
        if not ok then error(a, 0) end
        return a, b, c
    end
end

--- `tira` dice si en ESTA llamada el juego llega de verdad al dado. Sin ello
--- se contarian tiradas que no existen: get_p_dollars solo tira cuando
--- ability.p_dollars es mayor que cero, y sale antes en cuanto la carta es un
--- joker. Contar de mas infla el denominador y hace pensar que tienes peor
--- suerte de la que tienes.
local function envuelve_lucky(metodo, clase, saca_valor, tira)
    if type(Card) ~= "table" or type(Card[metodo]) ~= "function" then return end
    local ref = Card[metodo]
    Card[metodo] = function(self, ...)
        -- Solo las de la suerte tiran el dado; en el resto esto no toca nada.
        local mira = type(self) == "table" and self.ability
                     and self.ability.effect == "Lucky Card"
        if not mira then return ref(self, ...) end

        local hubo_dado = true
        if tira then
            local ok, v = pcall(tira, self)
            hubo_dado = ok and v and true or false
        end

        local antes = self.lucky_trigger
        self.lucky_trigger = nil
        local a, b, c = ref(self, ...)
        local salto = self.lucky_trigger and true or false
        self.lucky_trigger = (antes or salto) or nil
        -- Si salto, hubo dado por definicion, aunque `tira` dijera que no.
        if hubo_dado or salto then
            pcall(apunta_lucky, self, clase, saca_valor(self), salto)
        end
        return a, b, c
    end
end

if CFG.track_deck then
    envuelve_lucky("get_chip_mult", "mult",
                   function(c) return c.ability and c.ability.mult end,
                   -- Sale con 0 antes de tirar si la carta es un joker.
                   function(c) return c.ability.set ~= "Joker" end)
    envuelve_lucky("get_p_dollars", "cash",
                   function(c) return c.ability and c.ability.p_dollars end,
                   -- El dado del dinero solo se tira con p_dollars > 0.
                   function(c) return (num(c.ability.p_dollars) or 0) > 0 end)
end


--------------------------------------------------------------
-- La Wheel of Fortune: cuantas usaste y que salio
--------------------------------------------------------------
--
-- 1 de 4 para ponerle una edicion a un joker al azar. El juego no guarda ni
-- cuantas usaste ni como fueron, asi que las dos cosas se apuntan aqui.
--
-- SON DOS ENGANCHES Y NO UNO, y cada uno mide una cosa distinta:
--
--   Card:use_consumeable   se llama una vez por uso -> el denominador
--   poll_edition           solo se llama si ACERTO  -> el numerador
--
-- Lo segundo merece explicacion. El juego tira el dado dentro de
-- use_consumeable (card.lua:1793), pero la edicion la elige mas tarde, en un
-- evento aplazado, asi que mirando el resultado del uso no se sabe como fue.
-- Lo que si se sabe es que `poll_edition("wheel_of_fortune", ...)` esta en la
-- rama del acierto y en ninguna otra: si se llama, salto, y ademas lo que
-- devuelve ES la edicion. Un solo envoltorio da las dos respuestas.
--
-- Ectoplasm y Hex pasan por el mismo trozo de codigo pero no llaman a
-- poll_edition —su edicion es fija— asi que no se cuelan aqui.
--
-- Va en G.GAME, que es lo que el juego serializa al guardar: asi la cuenta
-- sobrevive a cerrar y seguir la partida otro dia.

local WHEEL = "The Wheel of Fortune"

-- QUE EDICION SALIO, VENGA COMO VENGA.
--
-- El juego devuelve una tabla de banderas, { foil = true }. Steamodded
-- reemplaza poll_edition entera (src/overrides.lua) y devuelve una CADENA con
-- la clave, "e_foil". Como el envoltorio de abajo solo miraba la tabla, con
-- Steamodded puesto el acierto se contaba pero la edicion no: en el log
-- quedaba {"used":3,"hits":1} y ni rastro de que habia sido foil.
--
-- Se aceptan las tres formas que se han visto: la tabla de banderas, la
-- cadena "e_foil", y una tabla con la clave dentro (.key o .name), por si
-- alguna version la envuelve.
local EDICIONES = {
    foil = "foil", holo = "holo", polychrome = "polychrome",
    negative = "negative",
    e_foil = "foil", e_holo = "holo", e_polychrome = "polychrome",
    e_negative = "negative",
}

local function edicion_de(ed)
    if type(ed) == "string" then return EDICIONES[ed] end
    if type(ed) ~= "table" then return nil end
    -- { key = "e_foil" } o { name = "e_foil" }
    local k = ed.key or ed.name
    if type(k) == "string" and EDICIONES[k] then return EDICIONES[k] end
    -- { foil = true }
    for nombre, canon in pairs(EDICIONES) do
        if ed[nombre] == true then return canon end
    end
    return nil
end

local function whist()
    local g = G.GAME
    if type(g) ~= "table" then return nil end
    local t = g.runtrk_wheels
    if type(t) ~= "table" then
        t = { usos = 0, aciertos = 0, ed = {} }
        g.runtrk_wheels = t
    end
    if type(t.ed) ~= "table" then t.ed = {} end
    return t
end

if CFG.track_wheels and type(Card) == "table"
   and type(Card.use_consumeable) == "function" then
    local ref = Card.use_consumeable
    function Card:use_consumeable(...)
        pcall(function()
            if try(function() return self.ability.name end) ~= WHEEL then return end
            local t = whist(); if not t then return end
            t.usos = (t.usos or 0) + 1
        end)
        return ref(self, ...)
    end
end

if CFG.track_wheels and type(poll_edition) == "function" then
    local ref = poll_edition
    -- Es una funcion global del juego, no un metodo: se llama con la clave
    -- por delante y aqui solo interesa una.
    poll_edition = function(clave, ...)
        local ed = ref(clave, ...)
        if clave == "wheel_of_fortune" then
            pcall(function()
                local t = whist(); if not t then return end
                -- Sin edicion no hubo acierto: Steamodded puede devolver nil
                -- si ninguna entra en el reparto de pesos. Antes se contaba
                -- la llamada como acierto pasara lo que pasara.
                if ed == nil then return end
                t.aciertos = (t.aciertos or 0) + 1
                local nombre = edicion_de(ed)
                -- Una edicion de otro mod no se reparte en las cuatro del
                -- juego; el acierto queda contado y la pagina la vera como
                -- "nada", que es raro y no merece una columna propia.
                if nombre then t.ed[nombre] = (t.ed[nombre] or 0) + 1 end
            end)
        end
        return ed
    end
end

--- Lo que se manda: cuantas usaste, cuantas acertaron y de que fueron.
local function wheel_summary()
    if not CFG.track_wheels then return nil end
    local g = G.GAME
    local t = type(g) == "table" and g.runtrk_wheels or nil
    if type(t) ~= "table" then return nil end
    local usos = num(t.usos) or 0
    if usos == 0 then return nil end

    local ed = nil
    if type(t.ed) == "table" then
        for k, v in pairs(t.ed) do
            local n = num(v)
            if n and n > 0 then
                ed = ed or {}
                ed[k] = n
            end
        end
    end
    return { used = usos, hits = num(t.aciertos) or 0, editions = ed }
end


--------------------------------------------------------------
-- Lo que pedia cada ronda y lo que sacaste
--------------------------------------------------------------
--
-- Una lista en orden, con dos clases de entrada:
--
--   ciega jugada:   { round = 7, ante = 3, blind = "The Hook", need = 4000, got = 6300 }
--   ciega saltada:  { ante = 3, blind = "Big Blind", skip = true, tag = "Investment Tag" }
--
-- Van en la misma lista porque el orden en que pasaron es el dato: un salto
-- entre dos rondas tiene que dibujarse entre ellas.
--
-- Y hacen falta dos vias distintas para llenarla, porque **saltar una ciega no
-- avanza el contador de rondas**: ease_round(1) se llama solo desde
-- G.FUNCS.select_blind (button_callbacks.lua:2574). O sea que una ciega
-- saltada no tiene numero de ronda, y si se guardara indexando por ronda
-- desapareceria. De ahi que esto sea una lista y no una tabla por ronda.
--
--   * Las jugadas, mirando cada frame: el pedido es G.GAME.blind.chips y lo
--     conseguido G.GAME.chips.
--   * Los saltos, enganchando G.FUNCS.skip_blind.

--- El registro dentro de G.GAME.
local function rhist()
    local g = G.GAME
    if type(g) ~= "table" then return nil end
    local t = g.runtrk_rounds
    if type(t) ~= "table" then
        t = { list = {} }
        g.runtrk_rounds = t
    end
    if type(t.list) ~= "table" then t.list = {} end
    return t
end

--- El nombre de la ciega que toca en un hueco ("Small", "Big", "Boss").
--- round_resets.blind_choices guarda la clave y G.P_BLINDS el nombre
--- (UI_definitions.lua:1631).
local function blind_slot_name(slot)
    local key = try(function() return G.GAME.round_resets.blind_choices[slot] end)
    if type(key) ~= "string" then return slot end
    return try(function() return G.P_BLINDS[key].name end) or slot
end

--- Una pasada por la ronda en curso. Como con los jokers, es idempotente:
--- llamarla cada frame solo mueve el maximo conseguido.
local function sweep_round()
    if not CFG.track_rounds then return end
    local blind = G.GAME and G.GAME.blind
    if type(blind) ~= "table" or not blind.in_blind then return end
    local t = rhist(); if not t then return end

    local round = tonumber(G.GAME.round) or 0
    local got   = tonumber(G.GAME.chips) or 0
    local last  = t.list[#t.list]

    if not (last and not last.skip and last.round == round) then
        t.list[#t.list + 1] = {
            round = round,
            ante  = tonumber(try(function() return G.GAME.round_resets.ante end)),
            blind = try(function() return blind.name end),
            need  = tonumber(try(function() return blind.chips end)),
            got   = got,
        }
        return
    end

    -- El contador de puntos se anima al subir (ease_chips, un Event de tipo
    -- 'ease'), asi que un frame cualquiera lo pilla a medio camino. Se guarda
    -- el maximo de la ronda, que es el valor de verdad. Ya nos paso una vez
    -- leer el numero equivocado por no hacer esto.
    if got > (tonumber(last.got) or 0) then last.got = got end
    -- El requisito puede cambiar a mitad de ronda (The Wall y compania ajustan
    -- al entrar), asi que se refresca.
    local need = tonumber(try(function() return blind.chips end))
    if need then last.need = need end
end

--- Lo que se manda: la lista tal cual, que ya esta en orden.
local function round_history()
    if not CFG.track_rounds then return nil end
    local t = rhist(); if not t then return nil end
    if #t.list == 0 then return nil end
    local out = {}
    for _, e in ipairs(t.list) do
        if e.skip then
            out[#out + 1] = { skip = true, ante = e.ante, blind = e.blind, tag = e.tag }
        else
            out[#out + 1] = { round = e.round, ante = e.ante, blind = e.blind,
                              need = e.need, got = e.got }
        end
    end
    return out
end

--------------------------------------------------------------
-- Cuantas rondas aguanta cada joker
--------------------------------------------------------------
--
-- La pregunta es "que jokers pasaron por mi fila y cuanto duraron". Se podria
-- enganchar Card:add_to_deck y Card:remove_from_deck, que es lo que suena
-- natural, y es un error: el juego los llama de mas.
--
--   * Card:set_ability hace remove + add por su cuenta (card.lua:255 y :483)
--     cada vez que una carta cambia de habilidad, sin que nadie la haya
--     comprado ni vendido.
--   * Debufar y desdebufar una fila llama a los dos con from_debuff (:717,
--     :722), asi que cada ciega jefe pareceria vender y recomprar todo.
--
-- Asi que no se escucha: se mira. Cada frame se pasa por G.jokers.cards y se
-- apunta quien esta; cuando el contador de rondas cambia, a todos los que
-- estan se les suma una. "Rondas que aguanto" acaba siendo literalmente eso,
-- las rondas en las que estaba, y da igual como entrara —comprado, de un
-- paquete, creado por Wraith o Riff-raff— y como saliera —vendido, muerto o
-- agotado—.
--
-- Vive en G.GAME, que save_run() serializa entero, asi que cerrar el juego a
-- mitad de partida no pierde la cuenta.

--- Identidad de una carta. sort_id es el contador que Balatro asigna a cada
--- carta creada (card.lua:24) y se guarda y restaura con la partida (:5110,
--- :5212). Se le pega la clave del joker porque ese contador NO se restaura
--- al cargar —solo lo hace cada carta— y dos cartas podrian acabar con el
--- mismo numero; con la clave delante, dos jokers distintos no se mezclan.
local function joker_hist_uid(card)
    local key = try(function() return card.config.center.key end) or "?"
    return tostring(card.sort_id or card.ID or card) .. ":" .. tostring(key)
end

--- El registro dentro de G.GAME, creado vacio en cuanto hace falta.
local function jhist()
    local g = G.GAME
    if type(g) ~= "table" then return nil end
    local t = g.runtrk_jokers
    if type(t) ~= "table" then
        t = { seen = {}, last_round = -1, n = 0 }
        g.runtrk_jokers = t
    end
    if type(t.seen) ~= "table" then t.seen = {} end
    t.last_round = tonumber(t.last_round) or -1
    -- Cuantas altas van. Es lo que da el orden de compra, y tiene que vivir
    -- aqui dentro: contarlo por fuera lo perderia al cargar la partida.
    t.n = tonumber(t.n) or 0
    return t
end

--- Una pasada por la fila. Es idempotente dentro de la misma ronda, asi que
--- llamarla cada frame no cuenta de mas: el alta se hace una vez por carta y
--- la suma de rondas solo cuando el contador de rondas se mueve.
local function sweep_jokers()
    if not CFG.track_joker_history then return end
    local area = G.jokers
    if type(area) ~= "table" or type(area.cards) ~= "table" then return end
    local t = jhist(); if not t then return end

    local round = tonumber(G.GAME.round) or 0
    local nueva = round ~= t.last_round

    for _, c in ipairs(area.cards) do
        if type(c) == "table" and try(function() return c.ability.set end) == "Joker" then
            local uid = joker_hist_uid(c)
            local e = t.seen[uid]
            if not e then
                -- Alta en cuanto aparece, no al cambiar de ronda: un joker
                -- comprado y revendido en la misma tienda no llega a ninguna
                -- ronda, pero paso por la fila y tiene que constar.
                -- Si aparece con la ciega en juego, esa ronda ya cuenta: los
                -- jokers de la tienda entran entre rondas y no deben llevarse
                -- la que todavia no han jugado, pero uno creado a mitad de
                -- mano (Seance, un paquete abierto en plena ronda) si estuvo
                -- ahi. G.GAME.blind.in_blind es justo esa diferencia
                -- (blind.lua:184, state_events.lua:95), y se guarda con la
                -- partida.
                --
                -- El "and not nueva" evita contar esa ronda dos veces: si el
                -- alta cae en el mismo frame en que el contador avanza, la
                -- suma de abajo ya se la da.
                local jugando = try(function() return G.GAME.blind.in_blind end) and true or false
                t.n = t.n + 1
                e = {
                    key   = try(function() return c.config.center.key end),
                    name  = try(function() return c.ability.name end),
                    from  = round,      -- contador de rondas al aparecer
                    rounds = (jugando and not nueva) and 1 or 0,
                    ord   = t.n,        -- el orden en que fueron llegando
                }
                t.seen[uid] = e
            end
            if nueva then e.rounds = (tonumber(e.rounds) or 0) + 1 end
        end
    end

    if nueva then t.last_round = round end
end

--- Lo que se manda: una entrada por joker que haya pasado por la fila, en el
--- orden en que fueron llegando. Dos copias del mismo joker van por separado,
--- que es lo que se quiere saber.
---
--- El orden importa y no se puede reconstruir en el otro lado: ni por rondas
--- —dos jokers comprados en la misma tienda empatan— ni por la ronda de alta,
--- por lo mismo. Asi que viaja ya ordenado.
---
--- Y cada entrada dice si esa carta sigue en la fila. Tambien hay que decirlo
--- desde aqui: en la lista que se manda solo van clave, nombre y rondas, asi
--- que con dos Baron y uno vendido el otro lado no tiene con que saber cual de
--- los dos se quedo. Aqui si, comparando la carta misma.
local function joker_history()
    if not CFG.track_joker_history then return nil end
    local t = jhist(); if not t then return nil end

    -- Los que siguen en la fila ahora mismo, por identidad de carta.
    local vivos = {}
    local area = G.jokers
    if type(area) == "table" and type(area.cards) == "table" then
        for _, c in ipairs(area.cards) do
            if type(c) == "table" and try(function() return c.ability.set end) == "Joker" then
                vivos[joker_hist_uid(c)] = true
            end
        end
    end

    local out = {}
    for uid, e in pairs(t.seen) do
        if e.key or e.name then
            out[#out + 1] = {
                key    = e.key,
                name   = e.name,
                rounds = tonumber(e.rounds) or 0,
                from   = tonumber(e.from),
                kept   = vivos[uid] or nil,   -- nil y no false: no ocupa sitio
                ord    = tonumber(e.ord) or 0,
            }
        end
    end
    if #out == 0 then return nil end
    -- Los de un guardado viejo no traen ord: van al final, por nombre, en vez
    -- de colarse todos al principio empatados a cero.
    table.sort(out, function(a, b)
        if (a.ord > 0) ~= (b.ord > 0) then return a.ord > 0 end
        if a.ord ~= b.ord then return a.ord < b.ord end
        return tostring(a.name) < tostring(b.name)
    end)
    -- ord ya no hace falta fuera: el orden esta en la lista.
    for _, e in ipairs(out) do e.ord = nil end
    return out
end

--- Maximo que ha llegado a dar cada joker durante la partida.
--- Clave: el sort_id que Balatro asigna a cada carta, asi dos copias del
--- mismo joker se cuentan por separado.
local joker_peaks = {}

local function joker_uid(card)
    return card.sort_id or card.ID or tostring(card)
end

local function is_finite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

--- Registra lo que un joker acaba de aportar, quedandose con lo mas alto.
local function record_effect(card, effect)
    local id = joker_uid(card)
    for k, v in pairs(effect) do
        local bucket = EFFECT_KEYS[k]
        if bucket and is_finite(v) then
            -- x1 y +0 no aportan informacion
            local neutral = (bucket == "x_mult" and v == 1) or (bucket ~= "x_mult" and v == 0)
            -- Un joker que paga al puntuar (Golden Joker, Business Card...)
            -- no pasa por el cash out, asi que se suma aqui.
            if bucket == "dollars" and not neutral and CFG.track_money then
                pcall(money_add, "from", "scoring_jokers", v)
            end
            if not neutral then
                local p = joker_peaks[id]
                if not p then p = {}; joker_peaks[id] = p end
                if not p[bucket] or v > p[bucket] then p[bucket] = v end
            end
        end
    end
end

--- Campos que multiplican, en cualquiera de sus variantes: x_mult, h_x_mult,
--- perma_x_mult, Xmult, x_chips, h_x_chips...
local MULT_MARKERS = { "x_mult", "xmult", "x_chips", "xchips" }

local function is_multiplicative(k)
    local lower = k:lower()
    for _, m in ipairs(MULT_MARKERS) do
        if lower:find(m, 1, true) then return true end
    end
    return false
end

--- Estado acumulado guardado en card.ability (Hologram, Green Joker, Rocket...).
--- Se queda solo con los numeros que dicen algo.
---
--- El neutro depende del tipo de campo: en los que multiplican es el 1, y en
--- los que suman es el 0. Pero en los que multiplican el 0 tampoco dice nada:
--- Balatro deja a cero los multiplicadores que ese joker no usa (perma_x_mult,
--- h_x_mult...), asi que si no se descartan aparecen en todas las partidas.
local function ability_values(card)
    local a = card.ability
    if type(a) ~= "table" then return nil end

    local out, any = {}, false
    local function put(k, v)
        if not is_finite(v) then return end
        if is_multiplicative(k) then
            if v == 1 or v == 0 then return end
        elseif v == 0 then
            return
        end
        out[k] = v
        any = true
    end

    for k, v in pairs(a) do
        if not ABILITY_SKIP[k] then
            if type(v) == "number" then
                put(k, v)
            elseif k == "extra" and type(v) == "table" then
                for k2, v2 in pairs(v) do
                    if type(v2) == "number" then put("extra_" .. tostring(k2), v2) end
                end
            end
        end
    end
    return any and out or nil
end

-- Mismo motivo que en enc_number: "%d" da la vuelta a los 32 bits y un joker
-- con un x-mult enorme saldria con un numero absurdo en la etiqueta.
local function fmt_num(v)
    if v % 1 == 0 then return string.format("%.0f", v) end
    return (string.format("%.4f", v):gsub("0+$", ""):gsub("%.$", ""))
end

--- Numero que mejor resume lo que hace ese joker, con prioridad
--- xMult > +Mult > fichas > dinero. Prevalece lo medido durante la partida
--- sobre lo que este guardado en ability.
local function joker_headline(peak, abil)
    peak, abil = peak or {}, abil or {}
    local candidates = {
        { peak.x_mult  or abil.x_mult or abil.Xmult, "x_mult",  function(v) return "x" .. fmt_num(v) end },
        { peak.mult    or abil.mult,                 "mult",    function(v) return "+" .. fmt_num(v) end },
        { peak.chips   or abil.chips or abil.h_chips,"chips",   function(v) return "+" .. fmt_num(v) .. " chips" end },
        { peak.dollars or abil.p_dollars,            "dollars", function(v) return "$" .. fmt_num(v) end },
    }
    for _, c in ipairs(candidates) do
        local v, kind, show = c[1], c[2], c[3]
        if is_finite(v) and v ~= 0 and not (kind == "x_mult" and v == 1) then
            return v, kind, show(v)
        end
    end
    return nil
end

--------------------------------------------------------------
-- Solo partidas con los 150 jokers de base
--------------------------------------------------------------

-- Lista sacada de la tabla de jokers del propio juego (game.lua). Si un mod
-- anade jokers, sus claves llevan prefijo propio y no estan aqui, asi que la
-- partida se descarta y no ensucia el ranking.
local VANILLA_JOKERS = {}
for _, k in ipairs({
    "j_joker", "j_greedy_joker", "j_lusty_joker", "j_wrathful_joker",
    "j_gluttenous_joker", "j_jolly", "j_zany", "j_mad", "j_crazy",
    "j_droll", "j_sly", "j_wily", "j_clever", "j_devious", "j_crafty",
    "j_half", "j_stencil", "j_four_fingers", "j_mime", "j_credit_card",
    "j_ceremonial", "j_banner", "j_mystic_summit", "j_marble",
    "j_loyalty_card", "j_8_ball", "j_misprint", "j_dusk", "j_raised_fist",
    "j_chaos", "j_fibonacci", "j_steel_joker", "j_scary_face",
    "j_abstract", "j_delayed_grat", "j_hack", "j_pareidolia",
    "j_gros_michel", "j_even_steven", "j_odd_todd", "j_scholar",
    "j_business", "j_supernova", "j_ride_the_bus", "j_space", "j_egg",
    "j_burglar", "j_blackboard", "j_runner", "j_ice_cream", "j_dna",
    "j_splash", "j_blue_joker", "j_sixth_sense", "j_constellation",
    "j_hiker", "j_faceless", "j_green_joker", "j_superposition",
    "j_todo_list", "j_cavendish", "j_card_sharp", "j_red_card",
    "j_madness", "j_square", "j_seance", "j_riff_raff", "j_vampire",
    "j_shortcut", "j_hologram", "j_vagabond", "j_baron", "j_cloud_9",
    "j_rocket", "j_obelisk", "j_midas_mask", "j_luchador", "j_photograph",
    "j_gift", "j_turtle_bean", "j_erosion", "j_reserved_parking", "j_mail",
    "j_to_the_moon", "j_hallucination", "j_fortune_teller", "j_juggler",
    "j_drunkard", "j_stone", "j_golden", "j_lucky_cat", "j_baseball",
    "j_bull", "j_diet_cola", "j_trading", "j_flash", "j_popcorn",
    "j_trousers", "j_ancient", "j_ramen", "j_walkie_talkie", "j_selzer",
    "j_castle", "j_smiley", "j_campfire", "j_ticket", "j_mr_bones",
    "j_acrobat", "j_sock_and_buskin", "j_swashbuckler", "j_troubadour",
    "j_certificate", "j_smeared", "j_throwback", "j_hanging_chad",
    "j_rough_gem", "j_bloodstone", "j_arrowhead", "j_onyx_agate",
    "j_glass", "j_ring_master", "j_flower_pot", "j_blueprint", "j_wee",
    "j_merry_andy", "j_oops", "j_idol", "j_seeing_double", "j_matador",
    "j_hit_the_road", "j_duo", "j_trio", "j_family", "j_order", "j_tribe",
    "j_stuntman", "j_invisible", "j_brainstorm", "j_satellite",
    "j_shoot_the_moon", "j_drivers_license", "j_cartomancer",
    "j_astronomer", "j_burnt", "j_bootstraps", "j_caino", "j_triboulet",
    "j_yorick", "j_chicot", "j_perkeo"
}) do VANILLA_JOKERS[k] = true end

--- Primer joker de fuera de la lista que se ha visto en la partida.
--- nil = la run sigue siendo limpia.
local modded_joker_seen = nil

--- Solo mira jokers: mazos, tarots, stakes y demas se dejan pasar.
local function check_vanilla(center)
    if modded_joker_seen then return end
    if type(center) ~= "table" or center.set ~= "Joker" then return end
    local key = center.key
    if type(key) ~= "string" or not VANILLA_JOKERS[key] then
        modded_joker_seen = (type(key) == "string" and key)
            or (type(center.name) == "string" and center.name) or "?"
        log("modded joker detected (" .. modded_joker_seen ..
            "): this run will not be recorded")
    end
end

--- Repaso de los jokers que hay ahora mismo en la mano.
--- Hace falta ademas del hook de add_to_deck porque al cargar una partida
--- guardada las cartas se reconstruyen con CardArea:load y ese hook no salta.
local function scan_jokers_for_mods()
    if modded_joker_seen then return end
    if not (G.jokers and G.jokers.cards) then return end
    for _, c in ipairs(G.jokers.cards) do
        check_vanilla(c.config and c.config.center)
        if modded_joker_seen then return end
    end
end

-- Las doce manos de poker, en el orden en que las ensena el juego (handlist
-- de globals.lua): de la mejor a la peor. Se fija aqui y no se saca de
-- G.GAME.hands porque una tabla de Lua no tiene orden.
local HANDLIST = {
    "Flush Five", "Flush House", "Five of a Kind", "Straight Flush",
    "Four of a Kind", "Full House", "Flush", "Straight",
    "Three of a Kind", "Two Pair", "Pair", "High Card",
}

-- Nivel y veces jugada de cada mano al cerrar la partida.
--
-- El juego ya lleva esta cuenta el solo en G.GAME.hands, asi que no hay nada
-- que ir contando durante la run: se lee entera de una vez al final.
--
-- Se guarda tambien "visible": las tres manos secretas (Flush Five, Flush
-- House, Five of a Kind) no existen para el jugador hasta que las descubre, y
-- en el cuadro del juego salen como ??? . Sin ese dato la web no podria
-- distinguir "nivel 1, nunca jugada" de "ni sabias que existia".
--
-- Los niveles son los del FINAL de la partida, no un historico: se sabe a que
-- nivel llego cada mano, no cuando subio.
local function collect_hands()
    if not CFG.track_hands then return nil end
    local hands = G.GAME and G.GAME.hands
    if type(hands) ~= "table" then return nil end
    local out = {}
    local alguna = false
    for _, name in ipairs(HANDLIST) do
        local h = hands[name]
        if type(h) == "table" then
            out[name] = {
                level   = num(h.level),
                played  = num(h.played),
                chips   = num(h.chips),
                mult    = num(h.mult),
                visible = h.visible and true or false,
            }
            alguna = true
        end
    end
    -- Sin ninguna mano no se manda la clave: mejor que no venga a que venga
    -- un objeto vacio que la web tenga que distinguir de "no medido".
    if not alguna then return nil end
    return out
end

local function collect_jokers()
    local out = array({})
    if not CFG.include_jokers then return out end
    if not (G.jokers and G.jokers.cards) then return out end
    for _, c in ipairs(G.jokers.cards) do
        local center = c.config and c.config.center
        local abil = CFG.track_joker_values and try(function() return ability_values(c) end) or nil
        local peak = CFG.track_joker_values and joker_peaks[joker_uid(c)] or nil
        local value, kind, display = joker_headline(peak, abil)
        local st = try(function()
            local l, f, t, x = collect_stickers(c)
            return { l, f, t, x }
        end, {})
        local stickers, flags, tally, conflict = st[1], st[2] or {}, st[3], st[4]
        if conflict then
            log("WARNING: " .. tostring((center and center.name) or "joker") ..
                " is both eternal and perishable, which the base game cannot" ..
                " produce (they share a single if/elseif roll)." ..
                " Logged as-is; check whether another mod is applying them.", "error")
        end
        out[#out + 1] = {
            key     = center and center.key or nil,
            name    = center and center.name or nil,
            edition = c.edition and c.edition.key or nil,
            ability = abil,       -- estado acumulado (x_mult, mult, extra_*...)
            peak    = peak,       -- lo mas alto que llego a aportar de verdad
            value   = value,      -- el numero que lo resume
            value_type = kind,    -- "x_mult" | "mult" | "chips" | "dollars"
            display = display,    -- "x4.25", "+51", "+120 fichas"
            stickers   = stickers,          -- {"eternal","rental"} o nil
            eternal    = flags.eternal or nil,
            perishable = flags.perishable or nil,
            rental     = flags.rental or nil,
            perish_tally = tally,           -- rondas que le quedan
            sticker_conflict = conflict,    -- eternal + perishable: imposible
            debuffed = debuffed_for_good(c) or nil,
        }
    end
    return out
end

--- Identidad de Steam. Balatro carga luasteam en G.STEAM (solo Windows y macOS).
--- luasteam devuelve el SteamID64 como *userdata* precisamente porque un numero
--- de Lua (double, 53 bits) no puede representar 64 bits sin perder digitos:
--- por eso hay que pasarlo por tostring() y no por tonumber().
local function steam_id_to_string(id)
    local t = type(id)
    if t == "string" then
        return id, true
    elseif t == "userdata" or t == "cdata" or t == "table" then
        local s = try(function() return tostring(id) end)
        if s then
            s = s:gsub("[uUlL]+$", "")
            -- Descarta "userdata: 0x7f..." y similares: solo digitos.
            if s:match("^%d+$") then return s, true end
        end
    elseif t == "number" then
        -- Version antigua que devuelve un double: los ultimos digitos pueden
        -- no ser fiables, se marca como no exacto.
        return string.format("%.0f", id), id < 9007199254740992
    end
    return nil, false
end

local function collect_steam()
    local info = {}
    if not CFG.send_steam_id then return info end
    local S = G.STEAM
    if not S then return info end

    local raw = try(function() return S.user.getSteamID() end)
    if raw ~= nil then
        local id, exact = steam_id_to_string(raw)
        info.id = id
        info.exact = exact
        -- No hay getPersonaName() en luasteam: se pide el nombre del "amigo"
        -- que eres tu mismo pasando tu propio ID.
        info.name = try(function() return S.friends.getFriendPersonaName(raw) end)
    end
    if info.name == "" or info.name == "[unknown]" then info.name = nil end
    return info
end

--------------------------------------------------------------
-- Identidad: nombre de subida y codigo de usuario
--------------------------------------------------------------

-- Estos dos valores se editan desde la config del mod (Mods > Run Tracker >
-- Config) y Steamodded los guarda en config/RunTracker.jkr. Los valores por
-- defecto viven en config.lua.
MOD.config = MOD.config or {}
local UI = MOD.config
if type(UI.player_name) ~= "string" then UI.player_name = "" end
if type(UI.user_code)   ~= "string" then UI.user_code   = "" end
if type(UI.user_tag)    ~= "string" then UI.user_tag    = "" end
if type(UI.upload)      ~= "boolean" then UI.upload      = true end
if type(UI.notice_seen) ~= "boolean" then UI.notice_seen = false end
--- TRES RANURAS DE LOG EXTRA.
---
--- Antes esto era una lista de hasta ocho "cuadernos" que se abrian y se
--- cerraban con dos botones. Son tres casillas: lo que escribas en una es
--- el fichero al que se graba, y borrarla deja de grabar. Sin botones, sin
--- estado invisible, y se ve de un vistazo a donde va cada partida.
---
--- Se guardan como tres campos sueltos y no como lista porque es lo que
--- enlaza cada casilla con su sitio en la configuracion: la lista obligaba
--- a reconstruirla entera en cada pulsacion.
local SLOTS = { "log_slot_1", "log_slot_2", "log_slot_3" }
for _, k in ipairs(SLOTS) do
    if type(UI[k]) ~= "string" then UI[k] = "" end
end

--- Lo que hubiera de la version de los cuadernos pasa a las ranuras. Caben
--- tres; si alguien tenia mas abiertos, los de sobra dejan de escribirse.
--- Sus ficheros NO se borran: siguen en la carpeta con lo que ya tenian, y
--- se pueden cargar en la web igual.
if type(UI.extra_logs) == "table" and #UI.extra_logs > 0 then
    -- Cada cuaderno va a la siguiente ranura LIBRE, no a la siguiente a
    -- secas: si una ya tuviera algo escrito, ocupar su turno con ella haria
    -- desaparecer ese cuaderno teniendo las otras dos vacias.
    for _, v in ipairs(UI.extra_logs) do
        if type(v) == "string" and v ~= "" then
            for _, k in ipairs(SLOTS) do
                if UI[k] == "" then UI[k] = v break end
            end
        end
    end
    UI.extra_logs = nil
end

--- SteamID64 en crudo. Se lee aunque send_steam_id este desactivado: el
--- codigo de usuario es un hash y el ID en si no sale de tu maquina.
local function raw_steam_id()
    local S = G and G.STEAM
    if not S then return nil end
    local raw = try(function() return S.user.getSteamID() end)
    if raw == nil then return nil end
    return (steam_id_to_string(raw))
end

local function steam_persona()
    local S = G and G.STEAM
    if not S then return nil end
    local raw = try(function() return S.user.getSteamID() end)
    if raw == nil then return nil end
    local n = try(function() return S.friends.getFriendPersonaName(raw) end)
    if n == "" or n == "[unknown]" then return nil end
    return n
end

-- Alfabeto Crockford base32: sin I, L, O ni U, para que nadie confunda un
-- 1 con una I al dictar su codigo.
local CODE_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

--- Dos hashes independientes. Se usan multiplicadores y modulos pequenos a
--- proposito: Lua trabaja con doubles y asi el producto nunca pasa de 2^53,
--- que es donde dejarian de ser exactos.
local function hash_pair(s)
    local h1, h2 = 2166136261 % 2147483647, 5381
    for i = 1, #s do
        local b = s:byte(i)
        h1 = (h1 * 131 + b) % 2147483647
        h2 = (h2 * 33 + b) % 1073741789
    end
    return h1, h2
end

--- Mezcla final. Sin esto dos SteamID consecutivos (los de dos amigos, por
--- ejemplo) salen con codigos casi identicos, y eso confunde al compararlos.
--- Los multiplicadores son primos por debajo de 2^21 para que el producto
--- siga cabiendo exacto en un double.
local function mix(a, b)
    a = (a * 2097143 + b + 1) % 2147483647
    b = (b * 1048573 + a + 1) % 1073741789
    return a, b
end

--- 8 caracteres: "RT-7K3F9AQ2". Determinista, asi que el mismo SteamID da
--- siempre el mismo codigo aunque reinstales el juego o cambies de PC.
--- Se remezcla en cada caracter y se cogen bits del medio, no los de mas
--- abajo: los ultimos bits de una aritmetica modular tienen sesgo.
local function short_code(s)
    local a, b = hash_pair(s)
    a, b = mix(a, b)
    a, b = mix(a, b)
    local out = {}
    for i = 1, 8 do
        a, b = mix(a, b)
        local n = math.floor(a / 64) % 32
        out[i] = CODE_ALPHABET:sub(n + 1, n + 1)
    end
    return "RT-" .. table.concat(out)
end

--- Sin Steam no hay de donde derivarlo: se sortea uno y se guarda.
local function random_code()
    local out = {}
    for _ = 1, 8 do
        local n = math.random(1, #CODE_ALPHABET)
        out[#out + 1] = CODE_ALPHABET:sub(n, n)
    end
    return "RT-" .. table.concat(out)
end

--- Nombre del perfil de Balatro. Es el respaldo cuando no hay Steam: luasteam
--- solo esta si el juego arranca desde Steam con su API inicializada, y en
--- muchas instalaciones no lo esta.
--- Se ignora el valor por defecto ("P1", "P2"...), que no identifica a nadie.
local function profile_name()
    local p = G and G.PROFILES and G.SETTINGS and G.PROFILES[G.SETTINGS.profile]
    local n = p and p.name
    if type(n) ~= "string" or n == "" then return nil end
    if n:match("^P%d+$") then return nil end
    return n
end

--------------------------------------------------------------
-- Nombres que se puedan leer
--------------------------------------------------------------
--
-- Hubo un jugador que aparecia en blanco en la web. Su nombre no estaba
-- vacio: eran dos U+E0021, del bloque Tags de Unicode.
--
-- EL BLOQUE TAGS ES ASCII DISFRAZADO. U+E0020 a U+E007E son copias
-- invisibles de los caracteres ASCII 0x20 a 0x7E, uno a uno: U+E0021 es
-- TAG EXCLAMATION MARK, o sea "!". Quien se llama asi no se dejo el nombre
-- vacio, se puso uno que no se ve. Se le quita el disfraz y aparece el suyo;
-- aquel jugador se llamaba "!!".
--
-- El resto de invisibles no cifran ninguna letra —espacios de ancho cero,
-- rellenos Hangul, selectores de variacion, marcas de direccion— asi que no
-- hay nada que recuperar y se quitan.
--
-- Solo si despues de todo eso no queda nada visible se recurre al siguiente
-- nombre de la lista. No se bloquea nada ni se pierde ninguna partida: un
-- nombre ilegible es un nombre feo, no una partida invalida.

--- Lua 5.1 no trae libreria utf8, asi que se recorre a mano.
local function cps_utf8(s)
    local i, n = 1, #s
    return function()
        if i > n then return nil end
        local c = s:byte(i)
        local largo, cp
        if c < 0x80 then largo, cp = 1, c
        elseif c < 0xE0 then largo, cp = 2, c % 0x20
        elseif c < 0xF0 then largo, cp = 3, c % 0x10
        else largo, cp = 4, c % 0x08 end
        -- Secuencia cortada: se devuelve el byte crudo y se sigue. Un nombre
        -- mal codificado no puede tirar la subida de la partida.
        if i + largo - 1 > n then i = i + 1; return c end
        for k = 1, largo - 1 do
            local b = s:byte(i + k)
            if not b or b < 0x80 or b > 0xBF then i = i + 1; return c end
            cp = cp * 0x40 + (b % 0x40)
        end
        i = i + largo
        return cp
    end
end

local function enc_utf8(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
                           0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
                       0x80 + math.floor(cp / 0x1000) % 0x40,
                       0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

--- Los que no se ven y no dicen nada, por rangos.
local HUECOS = {
    {0x00AD, 0x00AD}, {0x034F, 0x034F}, {0x061C, 0x061C},
    {0x115F, 0x1160}, {0x17B4, 0x17B5}, {0x180B, 0x180E},
    {0x200B, 0x200F}, {0x202A, 0x202E}, {0x2060, 0x2064},
    {0x2066, 0x206F}, {0x3164, 0x3164}, {0xFE00, 0xFE0F},
    {0xFEFF, 0xFEFF}, {0xFFA0, 0xFFA0},
    -- Lo que queda del bloque Tags: la marca de idioma y la de cancelar,
    -- que no son letras de nada.
    {0xE0000, 0xE001F}, {0xE007F, 0xE007F},
}

local function es_hueco(cp)
    for _, r in ipairs(HUECOS) do
        if cp >= r[1] and cp <= r[2] then return true end
    end
    return false
end

--- Devuelve nil si no queda nada que se pueda leer.
local function nombre_legible(s)
    if type(s) ~= "string" or s == "" then return nil end
    local out = {}
    for cp in cps_utf8(s) do
        if cp >= 0xE0020 and cp <= 0xE007E then
            out[#out + 1] = string.char(cp - 0xE0000)   -- ASCII disfrazado
        elseif not es_hueco(cp) then
            out[#out + 1] = enc_utf8(cp)
        end
    end
    local r = table.concat(out)
    r = r:gsub("%s+", " "):gsub("^ +", ""):gsub(" +$", "")
    if r == "" then return nil end
    return r
end

--- Nombre con el que se suben las partidas. Se coge el primero que, una vez
--- hecho legible, deje algo:
---   1. lo escrito en la config del mod
---   2. player_name de settings.lua (compatibilidad)
---   3. tu nombre de Steam
---   4. el nombre de tu perfil de Balatro
---   5. "Anonymous"
--- El numero de cuatro cifras se pega despues, asi que dos "Anonymous" nunca
--- se confunden entre si.
---
--- Cada candidato se mira YA LIMPIO, no solo "no vacio": un nombre de Steam
--- hecho de invisibles pasaba el `~= ""` de antes y llegaba a la web en
--- blanco, tapando los siguientes de la lista que si servian.
local function resolved_player_name()
    return nombre_legible(UI.player_name)
        or nombre_legible(type(CFG.player_name) == "string" and CFG.player_name or nil)
        or nombre_legible(steam_persona())
        or nombre_legible(profile_name())
        or "Anonymous"
end

--- Numero de cuatro cifras que se pega al nombre: "TimelessC1#0042".
--- No se usa math.randomseed a proposito: el juego siembra math.random con
--- G.SEED y tocarlo desde aqui podria afectar a las tiradas de la partida.
--- En su lugar se mezclan varias fuentes de entropia que ya estan a mano.
local function random_tag()
    local t = tonumber(os.time()) or 0
    local c = math.floor((tonumber(os.clock()) or 0) * 1000000)
    local r = math.random(0, 9999)
    -- La direccion de una tabla recien creada varia en cada arranque.
    local addr = tonumber((tostring({}):match("0x(%x+)") or "0"):sub(-8), 16) or 0
    local n = (t * 7919 + c * 104729 + r * 31 + addr) % 10000
    return string.format("%04d", n)
end

--------------------------------------------------------------
-- Identidad persistente
--------------------------------------------------------------

-- El codigo y el numero del nombre viven en un fichero propio dentro de la
-- carpeta de guardado de Balatro, al lado de los resultados. Steamodded ya
-- guarda la config en config/RunTracker.jkr, pero eso es "del mod": este
-- fichero es tuyo y sigue ahi aunque borres la carpeta del mod.
local IDENTITY_FILE = "run_tracker_identity.txt"

local function identity_path()
    local dir = try(function() return love.filesystem.getSaveDirectory() end)
    if not dir or dir == "" then return nil end
    return dir .. "/" .. IDENTITY_FILE
end

--- Lee el fichero por las dos vias, igual que el txt de resultados:
--- love.filesystem no siempre ve lo que escribio el fallback io.open.
local function read_identity()
    local raw = try(function()
        if not love.filesystem.getInfo(IDENTITY_FILE) then return nil end
        return (love.filesystem.read(IDENTITY_FILE))
    end)
    if not raw then
        local path = identity_path()
        if path then
            local fh = io.open(path, "r")
            if fh then raw = fh:read("*a") fh:close() end
        end
    end
    if type(raw) ~= "string" then return {} end

    local out = {}
    for k, v in raw:gmatch("([%w_]+)%s*=%s*([^\r\n]*)") do
        out[k] = (v:gsub("%s+$", ""))
    end
    return out
end

local function write_identity(code, tag)
    local body = table.concat({
        "# Balatro Run Tracker - identity",
        "# Keep this file: it is what makes your user code and name tag",
        "# survive reinstalling or deleting the mod.",
        "user_code=" .. tostring(code or ""),
        "user_tag=" .. tostring(tag or ""),
        "",
    }, "\n")

    local ok = pcall(love.filesystem.write, IDENTITY_FILE, body)
    if ok and try(function() return love.filesystem.getInfo(IDENTITY_FILE) end) then
        return true
    end
    local path = identity_path()
    if path then
        local fh = io.open(path, "w")
        if fh then fh:write(body) fh:close() return true end
    end
    log("could not write " .. IDENTITY_FILE, "error")
    return false
end

local function valid_tag(v)  return type(v) == "string" and v:match("^%d%d%d%d$") ~= nil end
local function valid_code(v) return type(v) == "string" and v:match("^RT%-[0-9A-Z]+$") ~= nil end

--- Codigo y numero se resuelven juntos: los dos salen del mismo fichero y
--- asi solo se escribe una vez.
--- Orden: fichero de identidad > config del mod > se genera.
local identity_done = false
local function resolve_identity()
    if identity_done then return UI.user_code, UI.user_tag end
    identity_done = true

    local saved = read_identity()
    local code = valid_code(saved.user_code) and saved.user_code
              or (valid_code(UI.user_code) and UI.user_code) or nil
    local tag  = valid_tag(saved.user_tag) and saved.user_tag
              or (valid_tag(UI.user_tag) and UI.user_tag) or nil

    if not code then
        local sid = raw_steam_id()
        if sid then
            code = short_code("runtrk:" .. sid)
            UI.user_code_source = "steam"
        else
            code = random_code()
            UI.user_code_source = "random"
        end
        log("user code generated: " .. code .. " (" .. UI.user_code_source .. ")")
    end
    if not tag then
        tag = random_tag()
        log("name tag generated: #" .. tag)
    end

    UI.user_code, UI.user_tag = code, tag
    if UI.user_code_source == "" then UI.user_code_source = "restored" end
    pcall(SMODS.save_mod_config, MOD)
    if saved.user_code ~= code or saved.user_tag ~= tag then
        write_identity(code, tag)
    end
    return code, tag
end

local function resolved_user_code()
    local code = select(1, resolve_identity())
    return code
end

--- Numero de cuatro cifras del nombre. Se genera una vez y no se toca.
local function resolved_user_tag()
    local _, tag = resolve_identity()
    return tag
end

--- "TimelessC1#0042": lo que se ve en la web.
local function resolved_display_name()
    return resolved_player_name() .. "#" .. resolved_user_tag()
end

--- Colores reales de las fichas de apuesta (tomados de G.C en globals.lua).
local STAKE_HEX = {
    white = "CDD9DC", red    = "FE5F55", green  = "4BC292", black = "374244",
    blue  = "009DFF", purple = "8867A5", orange = "FDA200", gold  = "EAC058",
}

--- Convierte una tabla de color de LOVE {r,g,b,a} en hexadecimal.
local function to_hex(c)
    if type(c) ~= "table" or not c[1] or not c[2] or not c[3] then return nil end
    return string.format("%02X%02X%02X",
        math.floor((c[1] or 0) * 255 + 0.5),
        math.floor((c[2] or 0) * 255 + 0.5),
        math.floor((c[3] or 0) * 255 + 0.5))
end

--- Apuesta (stake) de la partida: nivel, clave, color y nombre localizado.
--- G.GAME.stake es un numero 1..8; G.P_STAKES lo relaciona con stake_white,
--- stake_red, etc. Se usa antes G.P_CENTER_POOLS.Stake para que las stakes
--- anadidas por otros mods tambien funcionen.
local function collect_stake()
    local info = {}
    local st = G.GAME and G.GAME.stake
    if st == nil then return info end

    local key, center
    if type(st) == "string" then
        key = st
        center = G.P_STAKES and G.P_STAKES[st] or nil
    else
        info.level = st
        center = try(function() return G.P_CENTER_POOLS.Stake[st] end)
        key = center and center.key or nil
        if not key and G.P_STAKES then
            for k, v in pairs(G.P_STAKES) do
                if v.stake_level == st or v.order == st then
                    key, center = k, v
                    break
                end
            end
        end
    end
    if not key then return info end

    local word = key:gsub("^stake_", "")
    info.key    = key
    info.colour = word:sub(1, 1):upper() .. word:sub(2)   -- White, Red, Green...
    info.label  = info.colour .. " Stake"                 -- "Green Stake"
    info.name   = try(function() return localize({ type = "name_text", key = key, set = "Stake" }) end)
                  or (center and center.name) or nil
    info.hex    = (center and to_hex(center.colour)) or STAKE_HEX[word]
    info.level  = info.level or (center and (center.stake_level or center.order)) or nil
    return info
end

--- Ciega en la que termino la partida.
--- Blind:get_type() devuelve 'Small' | 'Big' | 'Boss' segun el nombre.
--- En las boss el nombre localizado esta en loc_name y la clave estable
--- (bl_hook, bl_wall...) en config.blind.key.
local function collect_blind()
    local info = {}
    local b = G.GAME and G.GAME.blind

    if not b or not b.name or b.name == "" then
        -- La ciega se limpia al derrotarla; last_blind conserva la ultima.
        local lb = G.GAME and G.GAME.last_blind
        if lb and lb.name and lb.name ~= "" then
            info.name = lb.name
            info.type = lb.boss and "Boss"
                or (lb.name == "Small Blind" and "Small")
                or (lb.name == "Big Blind" and "Big") or nil
        end
        return info
    end

    info.type = try(function() return b:get_type() end)
    if not info.type then
        info.type = (b.name == "Small Blind" and "Small")
            or (b.name == "Big Blind" and "Big")
            or (b.boss and "Boss") or nil
    end

    info.name = b.loc_name
    if not info.name or info.name == "" then info.name = b.name end
    info.key      = try(function() return b.config.blind.key end)
    info.chips    = num(b.chips)
    info.disabled = b.disabled and true or nil
    return info
end

local function build_payload(result)
    local g = G.GAME or {}
    local blind = collect_blind()
    local stake = collect_stake()
    local steam = collect_steam()
    -- Comprobacion independiente: la puntuacion, alcanzo el objetivo?
    local beat_the_blind_value = nil
    if type(g.chips) == "number" and type(blind.chips) == "number" then
        beat_the_blind_value = g.chips >= blind.chips
    end
    return {
        schema       = 1,
        mod_version  = MOD and MOD.version or nil,
        result       = result,                              -- "win" | "loss"
        won          = (result == "win"),
        seed         = try(function() return g.pseudorandom.seed end),
        ante         = try(function() return g.round_resets.ante end),
        win_ante     = num(g.win_ante),
        round        = num(g.round),
        hands_played = num(g.hands_played),
        skips        = num(g.skips),
        dollars      = num(g.dollars),
        best_hand    = num(try(function() return g.round_scores.hand.amt end)),
        deck         = try(function() return g.selected_back.name end)
                       or try(function() return g.selected_back_key end),
        -- El nombre del mazo llega traducido si juegas en otro idioma; la
        -- clave no. La web se queda con la clave para agrupar.
        deck_key     = try(deck_key),
        stake          = num(g.stake),
        stake_level    = stake.level,     -- 1..8
        stake_key      = stake.key,       -- "stake_green"
        stake_colour   = stake.colour,    -- "Green"
        stake_label    = stake.label,     -- "Green Stake"
        stake_name     = stake.name,      -- nombre localizado ("Ficha Verde")
        stake_hex      = stake.hex,       -- "4BC292"
        blind_type     = blind.type,      -- "Small" | "Big" | "Boss"
        blind_name     = blind.name,      -- "Small Blind" | "The Hook" | ...
        blind_key      = blind.key,       -- "bl_small" | "bl_hook" | ...
        blind_chips    = blind.chips,     -- puntuacion que pedia la ciega
        round_score    = num(g.chips),    -- puntuacion conseguida en esa ronda
        round_pct      = (type(g.chips) == "number" and type(blind.chips) == "number"
                          and blind.chips > 0)
                         and (100 * g.chips / blind.chips) or nil,
        beat_blind     = beat_the_blind_value,
        blind_disabled = blind.disabled,  -- true si estaba anulada (Chicot...)
        challenge    = g.challenge or nil,
        seeded       = g.seeded and true or false,
        jokers       = collect_jokers(),
        money        = try(money_summary),
        -- Cada joker que paso por la fila y cuantas rondas aguanto.
        joker_history = try(joker_history),
        -- Lo que pedia cada ronda y lo que sacaste, con los saltos en su sitio.
        rounds = try(round_history),
        -- Los vales que canjeaste, en orden.
        vouchers = try(voucher_history),
        -- Las Wheel of Fortune: cuantas usaste, cuantas acertaron y de que.
        wheels = try(wheel_summary),
        hands        = try(collect_hands),
        -- El mazo al cerrar, con las de cristal rotas al final.
        deck         = CFG.track_deck and try(collect_deck) or nil,
        game_version = try(function() return G.VERSION end),
        platform     = try(function() return love.system.getOS() end),
        player         = try(resolved_player_name),   -- "TimelessC1"
        player_tag     = try(resolved_user_tag),      -- "0042"
        player_display = try(resolved_display_name),  -- "TimelessC1#0042"
        user_code      = try(resolved_user_code),     -- "RT-7K3F9AQ2", clave estable
        user_code_source = UI.user_code_source,       -- "steam" | "random"
        steam_id       = steam.id,        -- SteamID64 como texto
        steam_name     = steam.name,      -- nombre visible en Steam
        steam_id_exact = steam.id and steam.exact or nil,
        played_at    = os.time(),
    }
end

--------------------------------------------------------------
-- Persistencia local
--------------------------------------------------------------

local function append_file(file, line)
    pcall(function()
        love.filesystem.append(file, line .. "\n")
    end)
end

--------------------------------------------------------------
-- Cuadernos: logs extra, temporales, ademas del de siempre
--------------------------------------------------------------
--
-- La idea: "quiero medir mis partidas de octubre". Abres un cuaderno
-- llamado "Desafio Octubre" y a partir de ahi cada partida que acabes se
-- escribe DOS veces, en run_tracker_log.jsonl y en
-- run_tracker_log_Desafio_Octubre.jsonl. Cuando el mes acaba, lo cierras y
-- te queda ese fichero con justo esas partidas, listo para cargarlo en la
-- pestana "My stats" de la web.
--
-- El log general nunca se toca: sigue llevandolo todo, pase lo que pase con
-- los cuadernos. Y cerrar uno no borra nada, solo deja de escribir en el.

--- Tope de cuadernos a la vez. No hay razon para tener treinta, y cada uno
--- es una escritura mas por partida.
local MAX_EXTRA_LOGS = 8

--- El nombre que escribe el jugador se convierte en parte de un nombre de
--- fichero, asi que no puede pasar tal cual: los espacios se vuelven guiones
--- bajos y lo que no sea letra, cifra, guion o guion bajo se cae. Sin esto,
--- un "Octubre/2026" o un "..\\..\\algo" escribirian donde no deben.
---
--- Devuelve nil si no queda nada aprovechable.
local function clean_label(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", "_")
    -- Byte a byte, no por patron de clase: los acentos son multibyte en UTF-8
    -- y %w no los reconoce, asi que se quedarian a medias.
    s = s:gsub("[^%w_%-]", "")
    s = s:gsub("_+", "_"):gsub("^[_%-]+", ""):gsub("[_%-]+$", "")
    if s == "" then return nil end
    return s:sub(1, 40)
end

--- run_tracker_log_Desafio_Octubre.jsonl. Mismo prefijo y misma extension
--- que el log general a proposito: se ordenan juntos en la carpeta y la web
--- los reconoce igual.
local function extra_log_file(label)
    return "run_tracker_log_" .. label .. ".jsonl"
end

--- Las ranuras con algo escrito, ya limpias y sin repetidos.
--- Se limpia AQUI y no al escribir en la casilla: lo que teclea alguien va
--- cambiando letra a letra, y limpiarlo en caliente le borraria el espacio
--- recien pulsado mientras escribe "Run streak".
local function extra_logs()
    local out, seen = {}, {}
    for _, k in ipairs(SLOTS) do
        local c = clean_label(UI[k])
        if c and not seen[c:lower()] then
            seen[c:lower()] = true
            out[#out + 1] = c
        end
    end
    return out
end

--- Tope para que un servidor caido no llene el disco de partidas pendientes.
local MAX_PENDING = 500

local function count_lines(file)
    local n = 0
    pcall(function()
        if not love.filesystem.getInfo(file) then return end
        for _ in love.filesystem.lines(file) do n = n + 1 end
    end)
    return n
end

local function queue_pending(body)
    if count_lines(PENDING_FILE) >= MAX_PENDING then
        log("pending queue full (" .. MAX_PENDING .. "); run kept only in " ..
            TXT_FILE, "error")
        return
    end
    append_file(PENDING_FILE, body)
end

local function read_lines(file)
    local lines = {}
    pcall(function()
        if not love.filesystem.getInfo(file) then return end
        for line in love.filesystem.lines(file) do
            if line ~= "" then lines[#lines + 1] = line end
        end
    end)
    return lines
end

--------------------------------------------------------------
-- Salida legible en texto plano
--------------------------------------------------------------

local TXT_HEADER =
    "# Balatro Run Tracker - results\n" ..
    "# date | result | seed | ante | round | blind | points | deck, stake | best hand | jokers\n" ..
    "# joker stickers: [eternal] [perish N] [rental]  (N = rounds left)\n"

--- Puntuaciones enormes: 1234 -> "1234", 8.4e12 -> "8.4e+12".
local function fmt_score(v)
    if type(v) ~= "number" or v ~= v then return "?" end
    if math.abs(v) < 1e15 and v % 1 == 0 then return string.format("%.0f", v) end
    return string.format("%.3g", v)
end

--- "111144/300000 (37.0%)": lo conseguido, lo que pedia la ciega y el porcentaje.
local function score_desc(p)
    local got, need = p.round_score, p.blind_chips
    if type(got) ~= "number" then return "?" end
    if type(need) ~= "number" or need <= 0 then return fmt_score(got) .. "/?" end
    return string.format("%s/%s (%.1f%%)", fmt_score(got), fmt_score(need), 100 * got / need)
end

--- Apuesta con su color: "stake 3 Green".
local function stake_desc(p)
    if p.stake_label then return p.stake_label end
    local n = p.stake_level or (type(p.stake) == "number" and p.stake) or nil
    return n and ("Stake " .. n) or "Stake ?"
end

--- Descripcion corta de la ciega: "Small Blind", "Big Blind" o el nombre
--- del jefe tal cual ("The Needle").
local function blind_desc(p)
    local name = p.blind_name
    if p.blind_type == "Small" then
        name = "Small Blind"
    elseif p.blind_type == "Big" then
        name = "Big Blind"
    end
    if not name or name == "" then return "?" end
    return tostring(name) .. (p.blind_disabled and " (disabled)" or "")
end

local function joker_summary(list)
    local names = {}
    for _, j in ipairs(list or {}) do
        local n = j.name or j.key or "?"
        if j.edition then n = n .. " (" .. tostring(j.edition):gsub("^e_", "") .. ")" end
        n = n .. stickers_desc(j)
        if j.display then n = n .. " " .. j.display end
        names[#names + 1] = n
    end
    if #names == 0 then return "-" end
    return table.concat(names, ", ")
end

--- Ruta absoluta de un fichero dentro de la carpeta de guardado de Balatro.
local function save_path(name)
    local dir = try(function() return love.filesystem.getSaveDirectory() end)
    if not dir or dir == "" then return nil end
    return dir .. "/" .. name
end

--- Escribe en el txt. Intenta love.filesystem y, si no cuaja, cae a io.open
--- con la ruta absoluta. Si fallan las dos, lo dice bien alto en el log.
local function txt_append(text)
    local ok, err = pcall(love.filesystem.append, TXT_FILE, text)
    if ok and try(function() return love.filesystem.getInfo(TXT_FILE) end) then
        return true
    end

    local path = save_path(TXT_FILE)
    if path then
        local fh = io.open(path, "a")
        if fh then
            fh:write(text)
            fh:close()
            log("txt written through the fallback path (io.open): " .. path)
            return true
        end
    end

    log("COULD NOT WRITE " .. TXT_FILE ..
        " with love.filesystem (" .. tostring(err) ..
        ") nor with io.open at " .. tostring(path), "error")
    return false
end

--- La cabecera se escribe una sola vez, y solo si el fichero no existe ya.
--- Comprueba por las dos vias porque love.filesystem puede no ver el fichero
--- que escribio el fallback io.open.
local header_checked = false
local function ensure_header()
    if header_checked then return end
    header_checked = true

    local exists = try(function() return love.filesystem.getInfo(TXT_FILE) end) and true or false
    if not exists then
        local path = save_path(TXT_FILE)
        if path then
            local fh = io.open(path, "r")
            if fh then fh:close() exists = true end
        end
    end
    if not exists then txt_append(TXT_HEADER) end
end

local function write_txt(p)
    if not CFG.write_txt then return end
    local ok, err = pcall(function()
        ensure_header()
        local line = string.format(
            "%s | %-4s | %-10s | Ante %-2s | Round %-2s | %-22s | Pts %-26s | %s, %s | Best hand: %s | %s",
            os.date("%Y-%m-%d %H:%M:%S"),
            p.result == "win" and "WIN" or "LOSE",
            tostring(p.seed or "?"),
            tostring(p.ante or "?"),
            tostring(p.round or "?"),
            blind_desc(p),
            score_desc(p),
            tostring(p.deck or "?"),
            stake_desc(p),
            tostring(p.best_hand or 0),
            joker_summary(p.jokers)
        )
        txt_append(line .. "\n")
    end)
    if not ok then
        log("failed to format the txt line: " .. tostring(err), "error")
    end
end

--------------------------------------------------------------
-- Envio
--------------------------------------------------------------

local https
do
    local ok, mod_https = pcall(require, "SMODS.https")
    if ok then https = mod_https end
    if not https then
        local ok2, native = pcall(require, "https")
        if ok2 then https = native end
    end
end

--------------------------------------------------------------
-- Estado de la pestana de configuracion
--------------------------------------------------------------

--- Lo que se lee bajo los controles. Nunca vacio: un G.UIT.T sin texto se
--- queda sin ancho y el nodo desaparece.
local SEED_UI = { status = "Run Tracker is ready", code = "" }


G.FUNCS = G.FUNCS or {}

-- Saltar una ciega. Se anota ANTES de dejar pasar la llamada, porque el propio
-- skip_blind mueve G.GAME.blind_on_deck al hueco siguiente
-- (button_callbacks.lua:2808): despues ya no se sabria cual se salto.
--
-- No avanza el contador de rondas, asi que esto es la unica forma de que el
-- salto conste. La etiqueta que te llevas sale del mismo sitio del que la saca
-- el juego, el tag_container del boton (:2800).
if CFG.track_rounds and type(G.FUNCS.skip_blind) == "function" then
    local skip_ref = G.FUNCS.skip_blind
    G.FUNCS.skip_blind = function(e, ...)
        pcall(function()
            local t = rhist(); if not t then return end
            local slot = G.GAME.blind_on_deck or "Small"
            local tag = try(function()
                return e.UIBox:get_UIE_by_ID("tag_container").config.ref_table.name
            end)
            t.list[#t.list + 1] = {
                skip  = true,
                ante  = tonumber(try(function() return G.GAME.round_resets.ante end)),
                blind = blind_slot_name(slot),
                tag   = tag,
            }
        end)
        return skip_ref(e, ...)
    end
end


G.FUNCS.runtrk_copy_code = function()
    local code = try(resolved_user_code, "")
    if code == "" then
        SEED_UI.status = "No user code yet"
        return
    end
    local copied = pcall(love.system.setClipboardText, code)
    SEED_UI.status = copied and (code .. " copied") or code
end

--------------------------------------------------------------
-- Vaciar una ranura de log extra
--------------------------------------------------------------
--
-- Borrar el nombre a mano son cuarenta pulsaciones de retroceso, y una ranura
-- se apaga justamente vaciandola: la via normal para dejar de grabar en un
-- fichero era la mas incomoda del panel. Con esto es un clic.
--
-- NO SE TOCA EL FICHERO. Vaciar la ranura solo deja de escribir en el; lo que
-- ya tenia sigue en la carpeta y se puede cargar en la web igual. Y el log
-- general nunca entra aqui.
--
-- SE BORRA CON LAS TECLAS DEL JUEGO, no asignando "" al campo.
--
-- La casilla de texto no se lee del campo de configuracion cada cuadro: al
-- crearse reparte el texto en una letra por nodo (`text.letters`) y lleva su
-- propio cursor. Poner UI[k] = "" dejaria el campo vacio y la casilla
-- mostrando el nombre de antes, y la siguiente tecla que se pulsara lo
-- reconstruiria desde los nodos. Asi que se hace lo que hace el boton de
-- pegar seed del juego (:946): engancharse a la casilla y mandar teclas.
local function clear_slot(e, i)
    local id = "runtrk_slot_" .. i
    -- El nombre que habia, para poder decir cual se cerro. Limpio, que es el
    -- que da el fichero: lo que se teclea puede llevar espacios y acentos.
    local antes = clean_label(UI[SLOTS[i]])
    local ok = pcall(function()
        local caja = e.UIBox:get_UIE_by_ID(id)
        -- Lo mismo que select_text_input: el nodo con las letras esta dos
        -- niveles por debajo del que lleva el id.
        G.CONTROLLER.text_input_hook = caja.children[1].children[1]
        G.CONTROLLER.text_input_id = id

        -- Al final y borrando hacia atras. El juego ignora el retroceso con
        -- la casilla ya vacia, asi que pasarse de pulsaciones no hace nada.
        for _ = 1, 40 do G.FUNCS.text_input_key({ key = "right" }) end
        for _ = 1, 40 do G.FUNCS.text_input_key({ key = "backspace" }) end
        -- Suelta el engancho y devuelve el color de reposo a la casilla.
        G.FUNCS.text_input_key({ key = "return" })
    end)

    -- Aunque lo de arriba fallara, el campo queda vacio: es el que decide a
    -- que ficheros se escribe. Peor una casilla que se vea mal un rato que
    -- seguir grabando en un fichero que el jugador dio por cerrado.
    UI[SLOTS[i]] = ""
    G.CONTROLLER.text_input_hook = nil
    pcall(SMODS.save_mod_config, MOD)

    -- Se dice el nombre que habia, no "ranura 2": las lineas no van numeradas
    -- en la lista, y el jugador reconoce el cuaderno por como lo llamo.
    local abiertos = #extra_logs()
    SEED_UI.status = (antes and ("Stopped recording to " .. extra_log_file(antes))
                            or "That one was already empty") ..
        (abiertos > 0 and ("  -  " .. abiertos .. " still recording") or "") ..
        (ok and "" or "  -  reopen Config to refresh the box")
    log("extra log slot " .. i .. " cleared by the player" ..
        (antes and (" (" .. antes .. ")") or ""))
end

for i = 1, 3 do
    G.FUNCS["runtrk_clear_slot_" .. i] = function(e) clear_slot(e, i) end
end

--------------------------------------------------------------
-- Avisar de que hay una version mas nueva
--------------------------------------------------------------
--
-- El servidor mete la ultima version publicada en la respuesta de cada
-- subida. No cuesta NADA: esa respuesta ya se enviaba y ya llegaba aqui,
-- solo trae un campo mas. Ni una peticion extra ni una lectura de base, que
-- es justo lo que no nos podemos permitir.
--
-- Lo que no cubre: si tienes la subida apagada nunca hablas con el servidor
-- y por tanto nunca te enteras. Es coherente —no mandas nada, no recibes
-- nada— y la alternativa seria llamar al servidor de alguien que pidio
-- expresamente no hacerlo.

--- "1.9.0" es MENOR que "1.10.0". Comparado como texto saldria al reves,
--- que es el error clasico y no se ve hasta que llegas a la version 10.
local function version_menor(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local ap, bp = {}, {}
    for n in a:gmatch("%d+") do ap[#ap + 1] = tonumber(n) end
    for n in b:gmatch("%d+") do bp[#bp + 1] = tonumber(n) end
    if #ap == 0 or #bp == 0 then return false end
    for i = 1, math.max(#ap, #bp) do
        local x, y = ap[i] or 0, bp[i] or 0
        if x ~= y then return x < y end
    end
    return false
end

--- Lee el campo de la respuesta sin parsear el JSON entero: es un dato
--- suelto y con forma fija, y el mod no lleva un decodificador.
local function lee_latest(res_body)
    if type(res_body) ~= "string" then return nil end
    local v = res_body:match('"latest"%s*:%s*"([%d%.]+)"')
    if v == "" then return nil end
    return v
end

--- Guardada en la config para que el aviso del menu salga UNA vez por
--- version y no en cada arranque, y para poder pintarlo en la pestana aunque
--- esa sesion no hayas subido nada todavia.
if type(UI.latest_seen) ~= "string" then UI.latest_seen = "" end
--- La que ya se enseño en el menu principal.
if type(UI.latest_shown) ~= "string" then UI.latest_shown = "" end

local function mia()
    return MOD and MOD.version or nil
end

--- true si hay una mas nueva que la instalada.
local function hay_actualizacion()
    local v = UI.latest_seen
    if type(v) ~= "string" or v == "" then return false end
    return version_menor(mia(), v)
end

local function nota_latest(res_body)
    local v = lee_latest(res_body)
    if not v or v == UI.latest_seen then return end
    UI.latest_seen = v
    pcall(SMODS.save_mod_config, MOD)
    if version_menor(mia(), v) then
        log("hay una version mas nueva publicada: " .. v ..
            " (esta es la " .. tostring(mia()) .. ")")
    end
end


--------------------------------------------------------------
-- Pestana de configuracion (Mods > Run Tracker > Config)
--------------------------------------------------------------

local function txt(str, scale, colour)
    return { n = G.UIT.T, config = {
        text = str, scale = scale or 0.4,
        colour = colour or G.C.UI.TEXT_LIGHT,
    } }
end

local function dyn_txt(tbl, key, scale, colour)
    return { n = G.UIT.T, config = {
        ref_table = tbl, ref_value = key, scale = scale or 0.35,
        colour = colour or G.C.UI.TEXT_INACTIVE,
    } }
end

--- Una fila. Cada elemento va en su propia columna: si se meten sueltos
--- dentro del R, el motor no les reserva ancho y se pisan unos a otros.
--- Es como monta el juego la fila de la seed en button_callbacks.lua.
local function row(nodes, align)
    local cols = {}
    for _, n in ipairs(nodes) do
        cols[#cols + 1] = {
            n = G.UIT.C,
            config = { align = "cm", padding = 0.04 },
            nodes = { n },
        }
    end
    return { n = G.UIT.R, config = { align = align or "cm", padding = 0.04 }, nodes = cols }
end

MOD.config_tab = function()
    local code = try(resolved_user_code, "?")
    local tag  = try(resolved_user_tag, "????")
    SEED_UI.code = code
    -- Ya legible: si tu nombre de Steam son caracteres invisibles, la vista
    -- previa de abajo saldria en blanco y pareceria que el mod esta roto.
    local persona = nombre_legible(steam_persona())
    -- El nombre que saldria si dejas el cuadro vacio.
    local auto = (persona or nombre_legible(profile_name()) or "Anonymous") ..
                 "#" .. tag
    -- Solo el dominio: la URL entera no cabe y lo que importa es a donde va.
    local host = CFG.endpoint ~= ""
        and (CFG.endpoint:match("^https?://([^/]+)") or CFG.endpoint)
        or "nowhere (no endpoint set)"

    -- Las filas se van metiendo en una lista en vez de escribirse de una
    -- pieza: asi una fila puede no estar. Con la tabla literal habia que
    -- dejar un nodo vacio en su lugar, que ocupa su hueco igual y entonces
    -- no se ahorra nada.
    local filas = {}
    local function fila(n) filas[#filas + 1] = n end

    -- Nombre + numero, todo en una linea. El numero es texto suelto, fuera
    -- del cuadro, asi que no hay forma de editarlo.
    fila(row({
        txt("Name  ", 0.35, G.C.UI.TEXT_INACTIVE),
        create_text_input({
            id          = "runtrk_name",
            ref_table   = UI,
            ref_value   = "player_name",
            w           = 3.6,
            h           = 0.6,
            max_length  = 24,
            prompt_text = persona or "Your name",
        }),
        txt(" #" .. tag, 0.4, G.C.BLUE),
    }))
    -- Con el cuadro lleno esta linea sobra: el nombre se ve. Vacio no,
    -- porque entonces sales con otro y conviene saber cual; sin Steam, "your
    -- Steam name" no explica nada y la gente acaba publicando como Anonymous
    -- sin enterarse.
    if UI.player_name == "" then
        fila(row({ txt("empty: you appear as " .. auto,
                       0.26, G.C.UI.TEXT_INACTIVE) }))
    end

    -- Codigo y su boton, en la misma fila.
    fila(row({
        txt("Code  ", 0.35, G.C.UI.TEXT_INACTIVE),
        txt(code .. "  ", 0.38, G.C.BLUE),
        UIBox_button({
            label = { "Copy" }, button = "runtrk_copy_code",
            colour = G.C.GREY, minw = 1.6, minh = 0.45, scale = 0.3,
        }),
    }))

    fila(row({
        create_toggle({
            label = "Upload my runs",
            ref_table = UI,
            ref_value = "upload",
            label_scale = 0.3,
            w = 2,
        }),
    }))

    -- TRES RANURAS DE LOG EXTRA.
    --
    -- Cada partida se escribe siempre en el log general. Ademas, por cada
    -- ranura con algo escrito, se escribe otra copia en
    -- run_tracker_log_<lo que pusiste>.jsonl.
    --
    -- Son casillas y no botones: escribir el nombre ya es encenderla y
    -- borrarlo apagarla, asi que no hay estado invisible ni "abrir" y
    -- "cerrar" que recordar, y se ve de un vistazo a donde va cada partida.
    fila(row({ txt("Logs  ", 0.3, G.C.UI.TEXT_INACTIVE),
               txt("name one to also record there, Clear to stop", 0.24,
                   G.C.UI.TEXT_INACTIVE) }))

    -- LA PRIMERA LINEA ES EL LOG GENERAL, Y NO SE TOCA.
    --
    -- Estaba solo mencionado en el pie, y eso hacia parecer que las unicas
    -- tres lineas de la lista eran todo lo que se graba. Es al contrario: el
    -- general lo lleva todo siempre y las otras son copias ademas de el. Va
    -- primero y con su nombre a la vista para que se entienda de un vistazo.
    --
    -- No es una casilla ni lleva Clear a proposito: dejar de grabar tus
    -- propias partidas no es una opcion del mod, y una casilla gris que no
    -- responde se lee como que algo esta roto. Asi que no hay casilla: es
    -- texto, como lo que es.
    fila(row({
        txt("    ", 0.3, G.C.UI.TEXT_INACTIVE),
        txt(LOG_FILE, 0.28, G.C.BLUE),
        txt("  always", 0.24, G.C.UI.TEXT_INACTIVE),
    }))

    for i, k in ipairs(SLOTS) do
        fila(row({
            txt("    ", 0.3, G.C.UI.TEXT_INACTIVE),
            create_text_input({
                id          = "runtrk_slot_" .. i,
                ref_table   = UI,
                ref_value   = k,
                w           = 4.4,
                h           = 0.55,
                max_length  = 40,
                -- Las tres iguales. La primera ponia "Run streak" de ejemplo,
                -- y un ejemplo en la casilla de arriba y "empty" en las otras
                -- dos se lee como que la primera es especial, que no lo es:
                -- las tres hacen lo mismo y da igual cual uses.
                prompt_text = "empty",
            }),
            -- Vaciar la casilla es lo que apaga la ranura, y a mano son
            -- cuarenta retrocesos. El boton va siempre, tenga algo escrito o
            -- no: aparecer y desaparecer movia las tres filas de sitio cada
            -- vez que se escribia la primera letra.
            UIBox_button({
                label = { "Clear" }, button = "runtrk_clear_slot_" .. i,
                colour = G.C.GREY, minw = 1.3, minh = 0.45, scale = 0.26,
            }),
        }))
    end

    -- El estado va en su propia fila: cambia de largo al pulsar un boton, y
    -- al lado de otra cosa la desplazaria cada vez.
    fila(row({ dyn_txt(SEED_UI, "status", 0.28) }))

    -- Version nueva. Aqui NO se va nunca, a diferencia del cartel del menu,
    -- que sale una vez. Quien lo cerro sin actualizar lo sigue teniendo a
    -- mano, y quien venga a esta pestana por cualquier otra cosa lo ve.
    if hay_actualizacion() then
        fila(row({
            txt("Update available: ", 0.3, G.C.UI.TEXT_INACTIVE),
            txt(UI.latest_seen, 0.34, G.C.BLUE),
            txt("   you are on " .. tostring(mia()), 0.26, G.C.UI.TEXT_INACTIVE),
        }))
    end

    -- Las dos lineas del pie, juntas: dicen lo mismo de antes en la mitad
    -- de sitio.
    fila(row({ txt(host .. "  -  local copy in " .. TXT_FILE,
                   0.24, G.C.UI.TEXT_INACTIVE) }))

    return {
        n = G.UIT.ROOT,
        config = { align = "cm", minw = 8, padding = 0.12, r = 0.1, colour = G.C.BLACK },
        nodes = filas,
    }
end

--------------------------------------------------------------
-- Aviso de la primera vez
--------------------------------------------------------------

-- Un mod que sube partidas solo no deberia hacerlo sin avisar. Se enseña una
-- vez, en el menu principal, con el nombre que va a aparecer y donde cambiarlo.
-- Queda anotado en la config, asi que no vuelve a salir.
local function first_run_notice()
    if UI.notice_seen then return end
    if not (G.STATES and G.STATE == G.STATES.MENU) then return end
    if G.OVERLAY_MENU then return end          -- ya hay otra cosa abierta
    if type(G.FUNCS.overlay_menu) ~= "function" then return end
    if type(create_UIBox_generic_options) ~= "function" then return end

    local shown = try(resolved_display_name, "?")
    local where = CFG.endpoint ~= ""
        and (CFG.endpoint:match("^https?://([^/]+)") or CFG.endpoint)
        or "nowhere: no server configured"

    local ok = pcall(function()
        G.SETTINGS.paused = true
        G.FUNCS.overlay_menu({
            definition = create_UIBox_generic_options({
                back_label = "OK",
                contents = {
                    row({ txt("Run Tracker is recording your runs", 0.5) }),
                    row({ txt("and uploading them to " .. where,
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt(" ", 0.25) }),
                    row({ txt("You appear as", 0.35, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt(shown, 0.6, G.C.BLUE) }),
                    row({ txt(" ", 0.25) }),
                    row({ txt("Change that name, or turn uploading off,",
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt("in  Mods > Tracker > Config",
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                },
            }),
        })
    end)

    -- Solo se da por visto si de verdad se ha llegado a enseñar.
    if ok then
        UI.notice_seen = true
        pcall(SMODS.save_mod_config, MOD)
        log("first-run notice shown (" .. shown .. ")")
    else
        log("could not show the first-run notice", "error")
    end
end

-- El cartel de version nueva. Mismo sitio y misma maquinaria que el de
-- primer arranque: el menu principal, antes de ponerse a jugar.
--
-- UNA VEZ POR VERSION, no en cada arranque. Un cartel que sale siempre se
-- aprende a cerrar sin leerlo en dos dias, y entonces ya no avisa de nada;
-- el que sale cuando hay algo nuevo se lee. Quien lo cierre y no actualice
-- lo vuelve a ver cuando salga la siguiente, y mientras tanto lo tiene en la
-- pestana de config, que no se va nunca.
local function update_notice()
    if not hay_actualizacion() then return end
    if UI.latest_shown == UI.latest_seen then return end
    -- Detras del de primer arranque: a quien acaba de instalar el mod no se
    -- le abren dos carteles seguidos.
    if not UI.notice_seen then return end
    if not (G.STATES and G.STATE == G.STATES.MENU) then return end
    if G.OVERLAY_MENU then return end
    if type(G.FUNCS.overlay_menu) ~= "function" then return end
    if type(create_UIBox_generic_options) ~= "function" then return end

    local nueva = UI.latest_seen
    local ok = pcall(function()
        G.SETTINGS.paused = true
        G.FUNCS.overlay_menu({
            definition = create_UIBox_generic_options({
                back_label = "OK",
                contents = {
                    row({ txt("Run Tracker " .. nueva .. " is out", 0.5) }),
                    row({ txt("you are on " .. tostring(mia()),
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt(" ", 0.25) }),
                    -- Por que deberia importarle: no es un capricho de
                    -- numero, es que sus partidas se guardan con menos datos.
                    row({ txt("Your runs still upload, but the newest",
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt("columns on the site stay empty for them",
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt(" ", 0.25) }),
                    row({ txt("Update from your mod manager, or from",
                        0.32, G.C.UI.TEXT_INACTIVE) }),
                    row({ txt("github.com/TimelessC1/balatro-run-tracker",
                        0.3, G.C.BLUE) }),
                },
            }),
        })
    end)

    if ok then
        UI.latest_shown = nueva
        pcall(SMODS.save_mod_config, MOD)
        log("update notice shown: " .. nueva .. " (esta es la " ..
            tostring(mia()) .. ")")
    end
end

--------------------------------------------------------------

--- on_done(enviada, info, codigo). El codigo llega tal cual para poder
--- distinguir "vuelve a intentarlo" de "esto no se va a arreglar solo".
local function post(body, on_done)
    if not CFG.enabled or CFG.endpoint == "" then
        return on_done(false, "disabled or no endpoint", nil)
    end
    -- Interruptor de la pestana de config. Se comprueba aqui y no en report()
    -- para que apagarlo tampoco reintente lo que quedo pendiente.
    if UI.upload == false then
        return on_done(false, "uploads turned off in the mod config", 0)
    end
    if not https then
        return on_done(false, "https module not available", nil)
    end

    local headers = { ["Content-Type"] = "application/json" }
    -- El token es opcional: el servidor publico no lo pide. Solo se manda si
    -- lo has rellenado, para instalaciones privadas que si lo exijan.
    if type(CFG.token) == "string" and CFG.token ~= "" then
        headers["Authorization"] = "Bearer " .. CFG.token
    end
    local opts = { method = "POST", headers = headers, data = body }

    local ok = pcall(function()
        if https.asyncRequest then
            https.asyncRequest(CFG.endpoint, opts, function(code, res_body)
                local good = type(code) == "number" and code >= 200 and code < 300
                -- La respuesta trae de paso la ultima version publicada.
                pcall(nota_latest, res_body)
                pcall(on_done, good, tostring(code) .. " " .. tostring(res_body), code)
            end)
        else
            -- fallback sincrono (bloquea un instante, solo si no hay async)
            local code, res_body = https.request(CFG.endpoint, opts)
            local good = type(code) == "number" and code >= 200 and code < 300
            pcall(nota_latest, res_body)
            pcall(on_done, good, tostring(code) .. " " .. tostring(res_body), code)
        end
    end)
    if not ok then on_done(false, "request threw an exception", nil) end
end

--- Merece la pena reintentar?
--- Un 429 (demasiadas peticiones) o un 5xx se arreglan esperando. Un 400 o un
--- 401 no: reencolarlos solo llena el fichero de pendientes y machaca el
--- servidor en cada arranque.
local function worth_retrying(code)
    if code == 0 then return false end               -- apagado a proposito
    if type(code) ~= "number" then return true end   -- fallo de red
    if code == 408 or code == 429 then return true end
    if code >= 500 then return true end
    if code >= 400 then return false end
    return true
end

local function report(result)
    -- Partidas con jokers de otros mods: no se guardan ni se envian.
    if CFG.only_vanilla_jokers then
        pcall(scan_jokers_for_mods)
        if modded_joker_seen then
            log("run ignored: uses a joker outside the 150 base ones (" ..
                modded_joker_seen .. ")")
            if CFG.write_txt then
                pcall(function()
                    ensure_header()
                    txt_append(string.format(
                        "# %s | run ignored: non-base joker (%s)\n",
                        os.date("%Y-%m-%d %H:%M:%S"), modded_joker_seen))
                end)
            end
            return
        end
    end

    local ok, payload = pcall(build_payload, result)
    if not ok or not payload then
        log("could not read the run data", "error")
        return
    end

    write_txt(payload)
    log("result written to " .. tostring(save_path(TXT_FILE) or TXT_FILE))

    local ok2, body = pcall(encode, payload)
    if not ok2 or not body then
        log("could not serialize the run", "error")
        return
    end

    if CFG.always_log_local then
        append_file(LOG_FILE, body)
        -- Y una copia en cada cuaderno abierto. La misma linea exacta, para
        -- que cualquiera de los ficheros se pueda cargar en la web igual que
        -- el general.
        local cuadernos = extra_logs()
        for _, label in ipairs(cuadernos) do
            append_file(extra_log_file(label), body)
        end
        if #cuadernos > 0 then
            log("also written to: " .. table.concat(cuadernos, ", "))
        end
    end
    log("run finished: " .. result .. " -> " .. body, "debug")

    -- Mazo de otro mod: queda guardado arriba, pero no se sube.
    if CFG.only_vanilla_decks and not deck_is_vanilla() then
        log("not uploaded: deck '" .. tostring(deck_key() or "?") ..
            "' is not from the base game. The run is still in " ..
            TXT_FILE .. " and " .. LOG_FILE)
        return
    end

    -- Modo local: sin endpoint no hay nada que enviar ni que encolar.
    if not CFG.enabled or CFG.endpoint == "" then
        log("NO ENDPOINT: the run was only saved to " .. TXT_FILE ..
            " (the site will not see it). Set endpoint in settings.lua.")
        return
    end

    post(body, function(sent, info, code)
        if sent then
            log("sent successfully (" .. tostring(info) .. ")")
        elseif code == 0 then
            -- No es un fallo: el jugador ha apagado las subidas.
            log("uploads are off; run saved only in " .. TXT_FILE)
        elseif worth_retrying(code) then
            log("send failed (" .. tostring(info) .. "), stored as pending")
            queue_pending(body)
        else
            -- 400, 401, 403... el servidor ha entendido la peticion y la ha
            -- rechazado. Reintentarla en cada arranque no la va a arreglar.
            log("run rejected by the server (" .. tostring(info) ..
                "), not queued. It stays in " .. TXT_FILE, "error")
        end
    end)
end

--- Se reintenta de una en una, no todas de golpe: un servidor con limite de
--- frecuencia contestaria 429 a la rafaga entera y volveriamos a encolarlas.
local function retry_pending()
    if not (CFG.enabled and CFG.retry_pending_on_boot) then return end
    if CFG.endpoint == "" or not https then return end
    local lines = read_lines(PENDING_FILE)
    if #lines == 0 then return end

    pcall(love.filesystem.remove, PENDING_FILE)
    log("retrying " .. #lines .. " pending runs")

    local i = 0
    local function next_one()
        i = i + 1
        local line = lines[i]
        if not line then return end
        post(line, function(sent, _, code)
            if not sent then
                if worth_retrying(code) then append_file(PENDING_FILE, line) end
                -- Si el servidor esta limitando, se deja el resto para el
                -- proximo arranque en vez de insistir.
                if code == 429 then
                    for j = i + 1, #lines do append_file(PENDING_FILE, lines[j]) end
                    log("server is rate limiting; the rest stays for next boot")
                    return
                end
            end
            next_one()
        end)
    end
    next_one()
end

--------------------------------------------------------------
-- Hooks
--------------------------------------------------------------

local reported = false

--- Nombre legible de un estado, para el log de diagnostico.
local function state_name(st)
    if not G.STATES then return tostring(st) end
    for name, value in pairs(G.STATES) do
        if value == st then return name end
    end
    return tostring(st)
end

--- Solo consideramos que hay una run real si existe una seed.
local function run_active()
    return G.GAME and G.GAME.pseudorandom and G.GAME.pseudorandom.seed and true or false
end

local function finish(result, via)
    if reported or not run_active() then return end
    reported = true
    log("end of run detected via " .. via .. " -> " .. result)
    report(result)
end

-- 1) Inicio / carga de partida: reinicia el flag.
--    Si cargas un save ya ganado (modo infinito) no se vuelve a reportar.
-- 0) Lo que cada joker aporta de verdad. Se envuelve Card:calculate_joker y se
--    guarda el maximo de cada tipo de efecto: asi los jokers cuyo valor depende
--    de la mano jugada (Supernova y compania) quedan con su cifra mas alta.
if CFG.track_joker_values and type(Card) == "table"
   and type(Card.calculate_joker) == "function" then
    local calc_ref = Card.calculate_joker
    function Card:calculate_joker(context)
        local a, b, c = calc_ref(self, context)
        if type(a) == "table" then pcall(record_effect, self, a) end
        return a, b, c
    end
end

-- 0b) Deteccion de jokers de otros mods. add_to_deck() salta cada vez que un
--     joker entra en la mano, asi que tambien pilla los que compras y vendes
--     antes de que termine la partida.
if type(Card) == "table" and type(Card.add_to_deck) == "function" then
    local add_to_deck_ref = Card.add_to_deck
    function Card:add_to_deck(from_debuff)
        pcall(check_vanilla, self.config and self.config.center)
        return add_to_deck_ref(self, from_debuff)
    end
end

-- 0b) Los vales canjeados. Va en su propio envoltorio y no colgado del de
-- Card:redeem que pone el contexto del dinero: si no, apagar track_money
-- apagaria tambien los vales, que no tienen nada que ver.
--
-- Se apunta ANTES de dejar pasar la llamada porque redeem consume las banderas
-- que dicen de donde venia el vale (card.lua:2153-2154): despues ya no se
-- sabria si salio de la tienda o de una etiqueta.
if CFG.track_vouchers and type(Card) == "table" and type(Card.redeem) == "function" then
    local redeem_ref = Card.redeem
    function Card:redeem(...)
        pcall(note_voucher, self)
        return redeem_ref(self, ...)
    end
end

-- 0c) Contadores de dinero.
if CFG.track_money then
    -- Casi nada se cobra en el momento. El juego encola el trabajo con
    -- G.E_MANAGER:add_event(Event({func = ...})) y ese func corre frames
    -- despues, cuando la marca de contexto ya se restauro. Entonces el pago
    -- llegaba a ease_dollars sin dueño y se adivinaba por el fichero, que es
    -- justo donde fallaba:
    --
    --   * Faceless Joker encola su ease_dollars (card.lua:3305), asi que el
    --     cobro caia en card.lua y salia como "consumables".
    --   * Comprar en la tienda mete TODA la compra dentro de un evento
    --     (button_callbacks.lua:2453) y el ease_dollars(-coste) esta ahi
    --     dentro (:2510). button_callbacks.lua no estaba en la lista, asi que
    --     el gasto entero salia como "other".
    --
    -- La marca se pone al CREAR el evento, que es cuando todavia se sabe
    -- quien lo pidio, y se repone mientras corre su func. Se envuelve Event
    -- y no EventManager:add_event porque el evento se construye antes de
    -- encolarse, y asi tambien quedan cubiertos los que se guardan para
    -- despues. Solo se envuelve si hay algo que recordar: lo demas pasa de
    -- largo, que esto se llama miles de veces por partida.
    if type(Event) == "table" and type(Event.init) == "function" then
        local ev_init = Event.init
        function Event:init(config, ...)
            ev_init(self, config, ...)
            local ctx, spend = money_ctx, money_ctx_spend
            if (ctx or spend) and type(self.func) == "function" then
                local fn = self.func
                self.func = function(...)
                    -- Se guarda y se repone en vez de limpiar: un evento
                    -- puede crear otro, y el de fuera tiene que recuperar
                    -- la suya al volver.
                    local prev, prev_spend = money_ctx, money_ctx_spend
                    money_ctx, money_ctx_spend = ctx, spend
                    -- pcall para que un fallo del juego no deje la marca
                    -- puesta y contamine todo lo que venga detras. El error
                    -- se vuelve a lanzar tal cual: aqui no se tapa nada.
                    local ok, a, b, c = pcall(fn, ...)
                    money_ctx, money_ctx_spend = prev, prev_spend
                    if not ok then error(a, 0) end
                    return a, b, c
                end
            end
        end
    end

    -- Total real de entradas y salidas: por aqui pasa todo.
    if type(_G.ease_dollars) == "function" then
        local ease_ref = _G.ease_dollars
        _G.ease_dollars = function(mod, ...)
            -- Fuera del pcall a proposito: caller_category cuenta niveles de
            -- pila y meterla dentro de otra funcion los desplazaria.
            local from_source = (not money_ctx) and caller_category() or nil
            pcall(function()
                if type(mod) == "number" and mod == mod then
                    local m = mny(); if not m then return end
                    if mod > 0 then
                        m.earned = m.earned + mod
                        local ctx = money_ctx or from_source
                        if ctx then money_add("from", ctx, mod) end
                    elseif mod < 0 then
                        m.spent = m.spent - mod
                        local ctx = money_ctx_spend or money_ctx or from_source
                        if ctx then money_add("spent_on", ctx, -mod) end
                    end
                end
            end)
            return ease_ref(mod, ...)
        end
    end

    -- El desglose del cobro de fin de ronda, con las categorias del juego.
    if type(_G.add_round_eval_row) == "function" then
        local row_ref = _G.add_round_eval_row
        _G.add_round_eval_row = function(config, ...)
            pcall(function()
                local c = config or {}
                local name = c.name
                if type(name) == "string" and name ~= "bottom" and c.dollars then
                    -- blind1, blind2... son la misma categoria.
                    local cat = name:gsub("%d+$", "")
                    -- La fila 'joker' sale de calculate_dollar_bonus sobre
                    -- G.jokers, G.consumeables y G.vouchers. Si alguna vez
                    -- llega algo que no es un joker, se separa igual.
                    if cat == "joker" and c.card and c.card.ability
                       and c.card.ability.set ~= "Joker" then
                        cat = "other_cards"
                    end
                    money_add("from", cat, c.dollars)
                end
            end)
            return row_ref(config, ...)
        end
    end

    -- Compras, rerolls y ventas.
    if type(G.FUNCS.buy_from_shop) == "function" then
        local buy_ref = G.FUNCS.buy_from_shop
        -- Solo marca el contexto. Contar aqui el coste ademas de dejarlo pasar
        -- por ease_dollars duplicaba las compras que ya tienen su propia via:
        -- un paquete pasa por aqui Y por Card:open, que tambien descuenta.
        G.FUNCS.buy_from_shop = function(...)
            local prev = money_ctx_spend
            money_ctx_spend = "shop"
            local a, b, c = buy_ref(...)
            money_ctx_spend = prev
            return a, b, c
        end
    end

    if type(G.FUNCS.reroll_shop) == "function" then
        local reroll_ref = G.FUNCS.reroll_shop
        G.FUNCS.reroll_shop = function(...)
            -- El numero de rerolls si se cuenta aqui: es un recuento, no
            -- dinero. El importe lo pone ease_dollars, que ademas acierta con
            -- los rerolls gratis (Chaos the Clown, D6 Tag): ahi no se cobra
            -- nada y leer reroll_cost habria sumado igual.
            pcall(function()
                local m = mny(); if m then m.rerolls = m.rerolls + 1 end
            end)
            local prev = money_ctx_spend
            money_ctx_spend = "rerolls"
            local a, b, c = reroll_ref(...)
            money_ctx_spend = prev
            return a, b, c
        end
    end

    -- Cambiar el boss con Director's Cut o Retcon cuesta $10 y se paga desde
    -- button_callbacks.lua, que no es de nadie: sin esto el gasto salia en
    -- "other". Va aparte de "rerolls", que son los de la tienda: no se paga
    -- en el mismo sitio ni por lo mismo. El juego no cobra si el cambio lo
    -- regala el Boss Tag (G.from_boss_tag), y como el importe lo pone
    -- ease_dollars, esos salen a 0 solos.
    if type(G.FUNCS.reroll_boss) == "function" then
        local rb_ref = G.FUNCS.reroll_boss
        G.FUNCS.reroll_boss = function(...)
            local prev = money_ctx_spend
            money_ctx_spend = "boss_reroll"
            local a, b, c = rb_ref(...)
            money_ctx_spend = prev
            return a, b, c
        end
    end

    -- Desafios que cobran por descartar (G.GAME.modifiers.discard_cost). El
    -- cobro es sincrono dentro de discard_cards_from_highlighted
    -- (state_events.lua:450), asi que basta con marcar la llamada.
    if type(G.FUNCS.discard_cards_from_highlighted) == "function" then
        local disc_ref = G.FUNCS.discard_cards_from_highlighted
        G.FUNCS.discard_cards_from_highlighted = function(...)
            local prev = money_ctx_spend
            money_ctx_spend = "discard_cost"
            local r = disc_ref(...)
            money_ctx_spend = prev
            return r
        end
    end

    -- Jokers que cobran llamando a ease_dollars desde dentro de su calculo.
    if type(Card) == "table" and type(Card.calculate_joker) == "function" then
        local cj_ref = Card.calculate_joker
        function Card:calculate_joker(...)
            -- Se guarda y se restaura en vez de poner a nil: Blueprint hace
            -- que esta funcion se llame dentro de si misma.
            local prev = money_ctx
            money_ctx = "jokers_inplay"
            local a, b, c = cj_ref(self, ...)
            money_ctx = prev
            return a, b, c
        end
    end

    -- Cartas con mejora de oro que tienes en mano al acabar la ronda. NO van
    -- por el cobro de fin de ronda: las dos listas que recorre evaluate_round
    -- son jokers (G.jokers, consumeables, vouchers) y objetos individuales
    -- (mazo, blind, desafio, stake, mods). Una carta de la mano no esta en
    -- ninguna.
    --
    -- Se engancha get_end_of_round_effect y NO get_h_dollars: ese getter lo
    -- llama tambien generate_UIBox_ability_table (card.lua:906), o sea la
    -- descripcion de la carta, asi que contaba $3 cada vez que se dibujaba
    -- un tooltip. get_end_of_round_effect solo lo llama el recuento de fin
    -- de ronda (common_events.lua:691).
    if type(Card) == "table" and type(Card.get_end_of_round_effect) == "function" then
        local eor_ref = Card.get_end_of_round_effect
        function Card:get_end_of_round_effect(...)
            local ret = eor_ref(self, ...)
            pcall(function()
                if type(ret) == "table" and type(ret.h_dollars) == "number"
                   and ret.h_dollars > 0 then
                    money_add("from", "gold_cards", ret.h_dollars)
                end
            end)
            return ret
        end
    end

    -- Bosses que te quitan dinero. The Ox lo pone a cero al jugar tu mano mas
    -- usada, con ease_dollars(-G.GAME.dollars) desde Blind:debuff_hand
    -- (blind.lua:605). Se marca la funcion entera y no solo The Ox, para que
    -- cualquier otro boss que cobre caiga tambien aqui.
    if type(Blind) == "table" and type(Blind.debuff_hand) == "function" then
        local debuff_ref = Blind.debuff_hand
        function Blind:debuff_hand(...)
            local prev = money_ctx_spend
            money_ctx_spend = "boss"
            local a, b, c = debuff_ref(self, ...)
            money_ctx_spend = prev
            return a, b, c
        end
    end

    -- Comprar un paquete (Card:open) y canjear un vale (Card:redeem) tienen
    -- su propio ease_dollars(-self.cost) y no pasan por buy_from_shop.
    --
    for _, fn in ipairs({ "open", "redeem" }) do
        if type(Card) == "table" and type(Card[fn]) == "function" then
            local ref = Card[fn]
            Card[fn] = function(self, ...)
                local prev = money_ctx_spend
                money_ctx_spend = "shop"
                local a, b, c = ref(self, ...)
                money_ctx_spend = prev
                return a, b, c
            end
        end
    end

    -- Tags que pagan al usarlos y no en el cobro de fin de ronda: Speed,
    -- Garbage, Handy y Economy llaman a ease_dollars desde Tag:apply_to_run
    -- (tag.lua:175-205). El Investment Tag si va por el cash out, asi que
    -- este hook no lo toca.
    if type(Tag) == "table" and type(Tag.apply_to_run) == "function" then
        local tag_ref = Tag.apply_to_run
        function Tag:apply_to_run(...)
            local prev = money_ctx
            money_ctx = "tag"
            local r = tag_ref(self, ...)
            money_ctx = prev
            return r
        end
    end

    -- Tarots y espectrales que dan dinero (Hermit, Temperance, Immolate).
    if type(Card) == "table" and type(Card.use_consumeable) == "function" then
        local uc_ref = Card.use_consumeable
        function Card:use_consumeable(...)
            local prev = money_ctx
            money_ctx = "consumables"
            local r = uc_ref(self, ...)
            money_ctx = prev
            return r
        end
    end

    -- Lo que paga una carta jugada: el sello dorado son $3, Lucky Card tira
    -- el dado, y p_dollars es el resto. get_p_dollars consume numeros
    -- aleatorios (la tirada de Lucky Card), asi que se llama UNA sola vez y
    -- se reparte su resultado; volver a llamarla cambiaria la partida.
    if type(Card) == "table" and type(Card.get_p_dollars) == "function" then
        local pd_ref = Card.get_p_dollars
        function Card:get_p_dollars(...)
            local ret = pd_ref(self, ...)
            pcall(function()
                if type(ret) ~= "number" or ret <= 0 then return end
                local rest = ret
                -- Misma condicion que usa el juego para el sello (card.lua).
                if self.seal == "Gold" and not self.ability.extra_enhancement then
                    money_add("from", "gold_seals", 3)
                    rest = rest - 3
                end
                if rest > 0 then
                    money_add("from",
                        self.lucky_trigger and "lucky_cards" or "cards", rest)
                end
            end)
            return ret
        end
    end

    -- El alquiler de los jokers con sticker rental. Card:calculate_rental()
    -- es una funcion dedicada (card.lua:2672) que cobra G.GAME.rental_rate
    -- por cada uno al acabar la ronda, asi que la atribucion es exacta.
    -- El alquiler tenia el mismo problema en potencia: paga con ease_dollars
    -- desde card.lua, asi que sumarlo aqui lo habria duplicado en Gold Stake.
    -- Tambien va por contexto.
    if type(Card) == "table" and type(Card.calculate_rental) == "function" then
        local rental_ref = Card.calculate_rental
        function Card:calculate_rental(...)
            local prev = money_ctx_spend
            money_ctx_spend = "rentals"
            local a, b, c = rental_ref(self, ...)
            money_ctx_spend = prev
            return a, b, c
        end
    end

    -- Vender: se marca el contexto y NO se suma aqui. Card:sell_card paga con
    -- ease_dollars desde card.lua, asi que sumarlo tambien en este hook lo
    -- contaba dos veces (y el fallback por fichero lo etiquetaba ademas como
    -- consumible). Una sola fuente de verdad: ease_dollars.
    if type(G.FUNCS.sell_card) == "function" then
        local sell_ref = G.FUNCS.sell_card
        G.FUNCS.sell_card = function(...)
            local prev = money_ctx
            money_ctx = "sales"
            local a, b, c = sell_ref(...)
            money_ctx = prev
            return a, b, c
        end
    end
end

-- NO USAR G.GAME.won PARA DECIDIR EL RESULTADO.
-- Balatro tiene un bug en end_round(): al terminar la ronda de la ciega final
-- pone won = true antes de comprobar si la has superado, asi que tambien se
-- activa cuando pierdes contra el jefe del ante 8.
--
--     if G.GAME.round_resets.ante == G.GAME.win_ante
--        and G.GAME.blind:get_type() == 'Boss' then
--         game_won = true
--         G.GAME.won = true          -- <-- antes del if game_over
--     end
--     if game_over then
--         G.STATE = G.STATES.GAME_OVER
--
-- Las senales fiables son otras:
--   * Derrota: entrar en G.STATES.GAME_OVER. El juego solo llega ahi cuando la
--     puntuacion no alcanza (end_round) o cuando te quedas sin cartas que robar.
--     Las dos son derrotas.
--   * Victoria: win_game(), que solo se llama en la rama en la que SI superaste
--     la ciega. G.GAME.win_notified se pone justo ahi y sirve igual.

local start_run_ref = Game.start_run
function Game:start_run(args)
    local ret = start_run_ref(self, args)
    joker_peaks = {}
    modded_joker_seen = nil
    -- Lo de cristales y suertudas es por partida: sin vaciarlo, la siguiente
    -- de la misma sesion heredaria los disparos de esta.
    suertudas = {}
    rotas = {}
    pcall(scan_jokers_for_mods)   -- partidas cargadas de un guardado
    -- Al cargar una partida ya ganada (modo infinito) no se vuelve a reportar.
    reported = (G.GAME and (G.GAME.win_notified or G.GAME.won)) and true or false
    log("start_run (reported=" .. tostring(reported) .. ")", "debug")
    return ret
end

-- 2) Vigilante de estado. Detector principal de la DERROTA.
local last_state = nil
local update_ref = Game.update
function Game:update(dt)
    local ret = update_ref(self, dt)
    pcall(function()
        -- Antes que nada, la pasada por la fila de jokers: es lo unico que hay
        -- que hacer todos los frames, y hacerla aqui la deja tambien cubierta
        -- por este pcall.
        sweep_jokers()
        sweep_round()
        if G.STATE ~= last_state then
            last_state = G.STATE
            log("state -> " .. state_name(G.STATE), "debug")
            if CFG.only_vanilla_jokers then scan_jokers_for_mods() end
            first_run_notice()
            update_notice()
            if G.STATES and G.STATE == G.STATES.GAME_OVER then
                -- Entrar en GAME_OVER siempre es perder, digan lo que digan
                -- G.GAME.won o el ante en el que estes.
                finish("loss", "cambio de estado a GAME_OVER")
            end
        end
        -- Victoria: win_notified solo se activa en la rama de ciega superada.
        if not reported and G.GAME and G.GAME.win_notified then
            finish("win", "G.GAME.win_notified")
        end
    end)
    return ret
end

-- 3) Red de seguridad para la derrota: primer frame del estado GAME_OVER.
if type(Game.update_game_over) == "function" then
    local game_over_ref = Game.update_game_over
    function Game:update_game_over(dt)
        if not reported and not G.STATE_COMPLETE then
            finish("loss", "update_game_over")
        end
        return game_over_ref(self, dt)
    end
end

-- 4) Victoria: win_game() es global y el juego solo la llama tras superar la
--    ciega final. Es la senal mas directa que hay.
if type(_G.win_game) == "function" then
    local win_game_ref = _G.win_game
    _G.win_game = function(...)
        local a, b, c = win_game_ref(...)
        pcall(finish, "win", "win_game()")
        return a, b, c
    end
end

--------------------------------------------------------------

local function boot_diagnostics()
    local save_dir = try(function() return love.filesystem.getSaveDirectory() end, "?")
    local lines = {}
    local function add(l) lines[#lines + 1] = l end

    add("")
    add("# ---------------------------------------------------------------")
    add("# Run Tracker " .. tostring(MOD and MOD.version or "?") ..
        " loaded on " .. os.date("%Y-%m-%d %H:%M:%S"))
    add("#   save folder          : " .. tostring(save_dir))
    add("#   RESULTS FILE         : " .. tostring(save_path(TXT_FILE)))
    add("#   settings.lua loaded  : " .. (SETTINGS_LOADED and "yes" or "NO (using defaults)"))
    add("#   player               : " .. tostring(try(resolved_display_name, "?")))
    add("#   user code            : " .. tostring(try(resolved_user_code, "?")) ..
        " (" .. tostring(UI.user_code_source ~= "" and UI.user_code_source or "?") .. ")")
    add("#   identity file        : " .. tostring(identity_path() or "?"))
    do
        local open = extra_logs()
        add("#   extra logs           : " ..
            (#open > 0 and table.concat(open, ", ") or "none"))
    end
    add("#   endpoint             : " .. (CFG.endpoint ~= "" and CFG.endpoint or "NOT CONFIGURED"))
    if ENDPOINT_WARNING then
        add("#   WARNING              : " .. ENDPOINT_WARNING)
    end
    if CFG.endpoint == "" then
        add("#   WARNING              : with no endpoint, runs only stay in this")
        add("#                          file; the site gets nothing. Fill in")
        add("#                          endpoint and token in settings.lua.")
    end
    add("#   uploads              : " .. (UI.upload ~= false and "on" or "OFF (mod config)"))
    add("#   base jokers only     : " .. (CFG.only_vanilla_jokers and "yes" or "no"))
    add("#   https module         : " .. (https and "available" or "not available"))
    add("#   Steam (luasteam)     : " .. (G.STEAM and "available" or "not available"))
    add("#   Game.update_game_over: " .. type(Game.update_game_over))
    add("#   G.STATES.GAME_OVER   : " .. tostring(G.STATES and G.STATES.GAME_OVER or "missing"))
    add("# ---------------------------------------------------------------")

    for _, l in ipairs(lines) do log((l:gsub("^# ", ""))) end
    if CFG.write_txt then
        ensure_header()
        txt_append(table.concat(lines, "\n") .. "\n")
    end
end

if CFG.enabled then
    boot_diagnostics()
    retry_pending()
else
    log("loaded but disabled in settings.lua")
end
