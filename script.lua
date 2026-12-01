-- ChessBlox Chess Analyzer (UAI UI Edition - Spatial Overlay)
-- Fixed: real board detection (ChessTables/<table>/Squares), working hint flip,
--        click-to-pick board, cached table lookup, castling inference, legal check.

local HttpService       = game:GetService("HttpService")
local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService        = game:GetService("RunService")
local LocalPlayer       = Players.LocalPlayer

local ChessRemotes = ReplicatedStorage:WaitForChild("ChessRemotes")
local GetAll       = ChessRemotes:WaitForChild("GetAll")

local PAWN, KNIGHT, BISHOP, ROOK, QUEEN, KING = 1, 2, 3, 4, 5, 6

local DEFAULT_CONFIG = {
    variants        = 3,
    autoWatch       = true,
    autoAnalyze     = true,
    pollInterval    = 1.5,
    showMoveHint    = true,
    flipHintZ       = false,
    useChessAPI     = false,
    engineSource    = "Auto",
    engineDepth     = 15,
    gameBotProfile  = 6,
    localDepth      = 7,
    localTime       = 8,
    hintBothSides   = true,
    autoMove        = false,
}
_G.ChessAPI_Config = type(_G.ChessAPI_Config) == "table" and _G.ChessAPI_Config or {}
for k, v in pairs(DEFAULT_CONFIG) do
    if _G.ChessAPI_Config[k] == nil then _G.ChessAPI_Config[k] = v end
end

-- HTTP & FEN helpers --------------------------------------------------------------
local function urlEncode(s)
    return (s:gsub("([^%w%-%.%_%~])", function(c) return string.format("%%%02X", string.byte(c)) end))
end

local function extractBody(resp)
    if type(resp) == "string" then return resp end
    if type(resp) == "table" then
        if type(resp.Body) == "string" then return resp.Body end
        if type(resp.body) == "string" then return resp.body end
    end
    return nil
end

-- Castling rights are not sent by GetAll, so infer them from the home squares.
-- (Correct until a king/rook moves away and returns; that only costs FEN fidelity.)
local function inferCastling(board)
    local s = ""
    if board[5] == KING and board[8] == ROOK then s ..= "K" end
    if board[5] == KING and board[1] == ROOK then s ..= "Q" end
    if board[61] == -KING and board[64] == -ROOK then s ..= "k" end
    if board[61] == -KING and board[57] == -ROOK then s ..= "q" end
    if s == "" then return "-" end
    return s
end

local function boardToFEN(board, turn, castle, ep, halfmove, fullmove)
    local pieceChars = { [1]="P",[2]="N",[3]="B",[4]="R",[5]="Q",[6]="K" }
    local fenParts = {}
    for rank = 8, 1, -1 do
        local rankStr, empty = "", 0
        for file = 1, 8 do
            local sq    = (rank - 1) * 8 + file
            local piece = board[sq] or 0
            if piece == 0 then empty += 1
            else
                if empty > 0 then rankStr ..= tostring(empty); empty = 0 end
                local ch = pieceChars[math.abs(piece)] or "?"
                rankStr ..= (piece > 0) and ch:upper() or ch:lower()
            end
        end
        if empty > 0 then rankStr ..= tostring(empty) end
        table.insert(fenParts, rankStr)
    end
    local boardFEN = table.concat(fenParts, "/")
    local turnFEN  = (turn == 1) and "w" or "b"

    local castleFEN = ""
    if type(castle) == "number" and castle > 0 then
        if bit32.band(castle,1) ~= 0 then castleFEN ..= "K" end
        if bit32.band(castle,2) ~= 0 then castleFEN ..= "Q" end
        if bit32.band(castle,4) ~= 0 then castleFEN ..= "k" end
        if bit32.band(castle,8) ~= 0 then castleFEN ..= "q" end
    else
        castleFEN = inferCastling(board)
    end
    if castleFEN == "" then castleFEN = "-" end

    local epFEN = "-"
    if type(ep) == "number" and ep >= 1 and ep <= 64 then
        epFEN = string.char(96 + ((ep - 1) % 8) + 1) .. tostring((ep - 1) // 8 + 1)
    end
    return string.format("%s %s %s %s %s %s", boardFEN, turnFEN, castleFEN, epFEN, tostring(halfmove or 0), tostring(fullmove or 1))
end

local function isLocalSeat(data, color)
    local seat = data[color]
    local seatId = type(seat) == "table" and (seat.userId or seat.userID or seat.id) or nil
    local topId = data[color == "white" and "seatedWhiteId" or "seatedBlackId"]
    local seatName = type(seat) == "table" and (seat.name or seat.username or seat.displayName) or seat
    local topName = data[color == "white" and "seatedWhite" or "seatedBlack"]

    local function idMatches(value)
        return value ~= nil and tonumber(value) == LocalPlayer.UserId
    end
    local function nameMatches(value)
        if type(value) ~= "string" then return false end
        local normalized = value:lower()
        return normalized == LocalPlayer.Name:lower() or normalized == LocalPlayer.DisplayName:lower()
    end

    return idMatches(seatId) or idMatches(topId) or nameMatches(seatName) or nameMatches(topName)
end

local function getCurrentTableData()
    local ok, result = pcall(function() return GetAll:InvokeServer() end)
    if ok and type(result) == "table" then
        for tableId, data in pairs(result) do
            if type(data) == "table" then
                local white = isLocalSeat(data, "white")
                local black = isLocalSeat(data, "black")
                if white then return tonumber(tableId) or tableId, data, 1 end
                if black then return tonumber(tableId) or tableId, data, -1 end
            end
        end
    end
    return nil, nil, nil
end

local function parseUCI(uci)
    if type(uci) ~= "string" or #uci < 4 then return nil end
    local fromFile = string.byte(uci:sub(1,1)) - 96
    local fromRank = tonumber(uci:sub(2,2))
    local toFile   = string.byte(uci:sub(3,3)) - 96
    local toRank   = tonumber(uci:sub(4,4))
    if not (fromFile and fromRank and toFile and toRank) then return nil end
    return { fromFile=fromFile, fromRank=fromRank, toFile=toFile, toRank=toRank }
end

-- Board discovery -----------------------------------------------------------------
-- Real structure: Workspace.ChessTables.<TableModel>.Board  (Part, ~3.4 studs)
--                 Workspace.ChessTables.<TableModel>.Squares.<1..64> (0.375 studs)
-- The old heuristic required a part wider than 15 studs, so it never matched.
local _manualBoard = nil
local _tableCache  = nil
local _tableCacheId = nil
local _activeTableId = nil

local function describeTable(inst)
    if not inst or not inst.Parent then return nil end
    if inst:IsA("BasePart") then
        local model = inst:FindFirstAncestorOfClass("Model")
        local squares = model and model:FindFirstChild("Squares")
        return { model = model, board = inst, squares = squares, name = model and model.Name or inst.Name }
    elseif inst:IsA("Model") and inst ~= workspace then
        local board = inst:FindFirstChild("Board")
        if not (board and board:IsA("BasePart")) then return nil end
        return { model = inst, board = board, squares = inst:FindFirstChild("Squares"), name = inst.Name }
    end
    return nil
end

local function tableCandidates()
    local out = {}
    local root = workspace:FindFirstChild("ChessTables")
    local containers = root and { root } or { workspace }
    for _, container in ipairs(containers) do
        for _, m in ipairs(container:GetChildren()) do
            if m:IsA("Model") then
                local d = describeTable(m)
                if d then table.insert(out, d) end
            end
        end
    end
    return out
end

local function resolveTable(preferredTableId)
    if preferredTableId ~= nil then
        local tablesRoot = workspace:FindFirstChild("ChessTables")
        local preferred = tablesRoot and tablesRoot:FindFirstChild("ChessTable_" .. tostring(preferredTableId))
        local exact = preferred and describeTable(preferred)
        if exact then
            _tableCache, _tableCacheId = exact, preferredTableId
            return exact
        end
    end
    if _manualBoard then
        local d = describeTable(_manualBoard)
        if d then return d end
        _manualBoard = nil
    end
    if _tableCache and _tableCache.board and _tableCache.board.Parent
        and (preferredTableId == nil or tostring(_tableCacheId) == tostring(preferredTableId)) then
        return _tableCache
    end

    local cands = tableCandidates()
    local uid = tostring(LocalPlayer.UserId)
    for _, c in ipairs(cands) do
        if c.name:find(uid, 1, true) then
            _tableCache = c
            return c
        end
    end

    local origin = LocalPlayer.Character and LocalPlayer.Character:GetPivot().Position
    local best, bestDist
    for _, c in ipairs(cands) do
        local dist = origin and (c.board.Position - origin).Magnitude or 0
        if not bestDist or dist < bestDist then best, bestDist = c, dist end
    end
    if best and (not bestDist or bestDist < 120) then
        _tableCache = best
        return best
    end
    return nil
end

-- Square -> world CFrame. Squares parts are exact and rotation-safe; the board
-- CFrame math is only a fallback for tables without a Squares folder.
local function getSquareFrame(t, file, rank)
    if _G.ChessAPI_Config.flipHintZ then
        file, rank = 9 - file, 9 - rank
    end
    local idx = (rank - 1) * 8 + file

    if t.squares then
        local part = t.squares:FindFirstChild(tostring(idx))
        if part and part:IsA("BasePart") then
            -- Top surface of board square plus a small clearance; keep the full board rotation.
            local delta = t.board.CFrame:PointToObjectSpace(part.Position)
            return t.board.CFrame * CFrame.new(delta.X, t.board.Size.Y / 2 + 0.035, delta.Z), part.Size.X, part.Size.Z
        end
    end

    local cf, size = t.board.CFrame, t.board.Size
    local sqX, sqZ = size.X / 8, size.Z / 8
    local xOff = (file - 4.5) * sqX
    local zOff = (rank - 4.5) * sqZ
    local yOff = size.Y / 2 + 0.03
    return cf * CFrame.new(xOff, yOff, zOff), sqX, sqZ
end

-- Submits a move through the game's own board API (same path the 2D board uses).
local function submitMove(uci, legalSet)
    local parsed = parseUCI(uci)
    if not parsed then return false, "unreadable move" end
    local from = (parsed.fromRank - 1) * 8 + parsed.fromFile
    local to   = (parsed.toRank - 1) * 8 + parsed.toFile
    if not legalSet then return false, "no live legal move list" end
    if not legalSet[from * 100 + to] then return false, "move is not in the server legal list" end

    local promo = nil
    local promoChar = uci:sub(5, 5)
    if promoChar and promoChar ~= "" then
        promo = ({ n = 2, b = 3, r = 4, q = 5 })[promoChar:lower()]
    end

    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    local api = playerGui and playerGui:FindFirstChild("Board2DApi")
    if not api then return false, "board API unavailable" end

    local ok, result = pcall(function() return api:Invoke("move", from, to, promo) end)
    if not ok then return false, tostring(result) end
    return true, result
end

local function clearMoveHighlight()
    for _, obj in ipairs(workspace:GetChildren()) do
        if obj.Name:match("^ChessAPI_Hint") then obj:Destroy() end
    end
end

local function applyMoveHighlight(uciMove)
    clearMoveHighlight()
    if not _G.ChessAPI_Config.showMoveHint then return false, "hints disabled" end
    local parsed = parseUCI(uciMove)
    if not parsed then return false, "bad move " .. tostring(uciMove) end

    local t = resolveTable(_activeTableId)
    if not t then
        warn("[ChessAPI] No chess table found. Use 'Pick Board' or _G.ChessAPI.setBoard().")
        return false, "no board"
    end

    -- Flat square tile that follows the board's rotation, with an optional outline.
    local function createTile(cf, sx, sz, color, name, transparency, outlined)
        local p = Instance.new("Part")
        p.Name = "ChessAPI_Hint_" .. name
        p.Shape = Enum.PartType.Block
        p.Size = Vector3.new(sx * 0.94, 0.035, sz * 0.94)
        p.CFrame = cf
        p.Color = color
        p.Material = Enum.Material.Neon
        p.Transparency = transparency
        p.Anchored = true
        p.CanCollide = false
        p.CanQuery = false
        p.CanTouch = false
        p.CastShadow = false
        p.Parent = workspace

        if outlined then
            local box = Instance.new("SelectionBox")
            box.Name = "Outline"
            box.Adornee = p
            box.Color3 = color
            box.LineThickness = 0.05
            box.SurfaceTransparency = 1
            box.Parent = p
        end
        return p
    end

    local fromCF, fromX, fromZ = getSquareFrame(t, parsed.fromFile, parsed.fromRank)
    local toCF, toX, toZ = getSquareFrame(t, parsed.toFile, parsed.toRank)
    createTile(fromCF, fromX, fromZ, Color3.fromRGB(90, 165, 255), "From", 0.62, false)
    createTile(toCF, toX, toZ, Color3.fromRGB(90, 235, 130), "To", 0.4, true)
    return true, t.name
end

-- Lichess API ---------------------------------------------------------------------
local function normalizeLichess(parsed, turn)
    if type(parsed.pvs) ~= "table" or #parsed.pvs == 0 then return nil, "no PVs" end
    local pv = parsed.pvs[1]
    local whiteEval = (type(pv.cp)=="number") and ((turn == 1) and (pv.cp/100) or -(pv.cp/100)) or nil
    local winChance = whiteEval and (50 + 50 * (2 / (1 + math.exp(-3.68208 * whiteEval)) - 1)) or nil
    local continuation = {}
    if type(pv.moves) == "string" then for mv in pv.moves:gmatch("%S+") do table.insert(continuation, mv) end end

    return {
        eval = whiteEval, mate = pv.mate, depth = parsed.depth, san = nil,
        lan = continuation[1] or nil, continuationArr = continuation, winChance = winChance,
        text = string.format("(lichess cloud-eval, %d knodes)", parsed.knodes or 0),
    }, nil
end

local function analyzeViaLichess(fen, options)
    local url = "https://lichess.org/api/cloud-eval?fen=" .. urlEncode(fen) .. "&multiPv=" .. tostring(options.variants or 1)
    local ok, resp = pcall(game.HttpGet, game, url)
    if not ok then return nil, "HttpGet failed: " .. tostring(resp) end

    local body = extractBody(resp)
    if not body or body == "" then return nil, "position not cached on Lichess" end

    local okDec, parsed = pcall(function() return HttpService:JSONDecode(body) end)
    if not okDec or type(parsed) ~= "table" then return nil, "JSON decode failed" end
    if parsed.error then return nil, tostring(parsed.error) end
    return normalizeLichess(parsed, options.turn or 1)
end

-- Fallback engines ----------------------------------------------------------------
-- ChessDB: large cloud database. `score` is centipawns from the side to move,
-- so it needs the same sign flip as Lichess.
local function analyzeViaChessDB(fen, options)
    local url = "https://www.chessdb.cn/cdb.php?action=queryall&board=" .. urlEncode(fen)
    local ok, resp = pcall(game.HttpGet, game, url)
    if not ok then return nil, "request failed: " .. tostring(resp) end

    local body = extractBody(resp)
    if not body or body == "" then return nil, "empty response" end
    if body:find("unknown", 1, true) then return nil, "position unknown to ChessDB" end

    local best, bestScore
    for entry in body:gmatch("[^|]+") do
        local mv = entry:match("move:([^,|%s]+)")
        local sc = entry:match("score:([^,]+)")
        local num = sc and tonumber(sc)
        if mv and num and (not bestScore or num > bestScore) then
            best, bestScore = mv, num
        end
    end
    if not best or not bestScore then return nil, "no scored move in response" end

    -- ChessDB scores for the side to move; normalize to White perspective.
    local whiteEval = ((options.turn or 1) == 1) and (bestScore / 100) or -(bestScore / 100)
    return {
        eval = whiteEval, mate = nil, depth = nil, san = nil, lan = best,
        continuationArr = { best },
        winChance = 50 + 50 * (2 / (1 + math.exp(-3.68208 * whiteEval)) - 1),
        text = "(chessdb.cn, side-to-move score)",
    }, nil
end

-- Stockfish Online: live engine. `evaluation` is already white-relative
-- (verified: black to move while down a queen returns a positive score).
local function analyzeViaStockfishOnline(fen, options)
    local depth = math.clamp(math.floor(tonumber(options.depth) or 12), 1, 15)
    local url = "https://stockfish.online/api/s/v2.php?fen=" .. urlEncode(fen) .. "&depth=" .. tostring(depth)
    local ok, resp = pcall(game.HttpGet, game, url)
    if not ok then return nil, "request failed: " .. tostring(resp) end

    local body = extractBody(resp)
    if not body or body == "" then return nil, "empty response" end

    local okDec, parsed = pcall(function() return HttpService:JSONDecode(body) end)
    if not okDec or type(parsed) ~= "table" then return nil, "JSON decode failed" end
    if parsed.success == false then return nil, tostring(parsed.error or "request rejected") end

    local best = tostring(parsed.bestmove or ""):match("bestmove%s+(%S+)")
    if not best then return nil, "no best move in response" end

    local continuation = {}
    if type(parsed.continuation) == "string" then
        for mv in parsed.continuation:gmatch("%S+") do table.insert(continuation, mv) end
    end
    if #continuation == 0 then table.insert(continuation, best) end

    local evalWhite = tonumber(parsed.evaluation)
    local mate = tonumber(parsed.mate)
    return {
        eval = evalWhite, mate = mate, depth = depth, san = nil, lan = best,
        continuationArr = continuation,
        winChance = evalWhite and (50 + 50 * (2 / (1 + math.exp(-3.68208 * evalWhite)) - 1)) or nil,
        text = string.format("(stockfish.online, depth %d)", depth),
    }, nil
end

-- Server legal-move list: GetAll sends codes as from*100 + to (1-based squares).
local function legalMoveSet(data)
    if type(data) ~= "table" or type(data.legal) ~= "table" then return nil end
    local set, count = {}, 0
    for _, code in ipairs(data.legal) do
        if type(code) == "number" and code < 10000 then
            local from, to = math.floor(code / 100), code % 100
            if from >= 1 and from <= 64 and to >= 1 and to <= 64 then
                set[from * 100 + to] = true
                count += 1
            end
        end
    end
    return count > 0 and set or nil
end

-- The game's own ChessAI (used by its bots); input is a reconstructed ChessEngine state.
local function analyzeViaGameEngine(position, options)
    local t0 = os.clock()
    local shared = ReplicatedStorage:FindFirstChild("ChessShared")
    local engineModule = shared and shared:FindFirstChild("ChessEngine")
    local aiModule = shared and shared:FindFirstChild("ChessAI")
    if not engineModule or not aiModule then return nil, "in-game engine modules unavailable" end

    local okEngine, ChessEngine = pcall(require, engineModule)
    if not okEngine or type(ChessEngine) ~= "table" then return nil, "could not load ChessEngine" end
    local okAI, ChessAI = pcall(require, aiModule)
    if not okAI or type(ChessAI) ~= "table" then return nil, "could not load ChessAI" end

    local state = ChessEngine.new()
    state.board = table.clone(position.board)
    state.turn = position.turn or 1
    -- GetAll omits castling/en-passant rights; don't invent them for local evaluation.
    state.castle = 0
    state.ep = nil
    state.halfmove = 0
    state.fullmove = 1
    state.kingSq = {}
    for square = 1, 64 do
        if state.board[square] == 6 then state.kingSq[1] = square end
        if state.board[square] == -6 then state.kingSq[-1] = square end
    end
    if not state.kingSq[1] or not state.kingSq[-1] then return nil, "live board is missing a king" end

    local liveLegal = position.legal and legalMoveSet(position)
    if liveLegal then
        local nativeLegal = {}
        for _, move in ipairs(ChessEngine.legalMoves(state)) do nativeLegal[move.from * 100 + move.to] = true end
        local matched = 0
        for code in pairs(liveLegal) do if nativeLegal[code] then matched += 1 end end
        if matched == 0 then return nil, "local move generator disagrees with live legal moves" end
    end

    local profileIndex = math.clamp(math.floor(tonumber(options.gameBotProfile) or 6), 1, #(ChessAI.Bots or {}))
    local preset = ChessAI.Bots and ChessAI.Bots[profileIndex]
    if not preset then return nil, "in-game bot profile unavailable" end
    -- Custom search profile: full strength, no noise or deliberate blunders.
    local profile = {
        name = "Local search",
        depth = math.clamp(math.floor(tonumber(options.localDepth) or 7), 1, 8),
        time = math.clamp(tonumber(options.localTime) or 8, 1, 20),
        noise = 0,
        blunder = 0,
        q = true,
    }
    local okChoice, move = pcall(ChessAI.chooseMove, ChessEngine.copy(state), profile)
    if not okChoice then return nil, "game AI error: " .. tostring(move) end
    if type(move) ~= "table" or not move.from or not move.to then return nil, "game AI returned no move" end

    local moveCode = move.from * 100 + move.to
    if liveLegal and not liveLegal[moveCode] then return nil, "game AI move is not in live legal list" end
    local lan = ChessEngine.squareName(move.from) .. ChessEngine.squareName(move.to)
    if move.promo then lan ..= ({ [2]="n", [3]="b", [4]="r", [5]="q" })[move.promo] or "q" end

    -- rootScore is from the side-to-move viewpoint; normalize for display.
    local evalWhite = (tonumber(move.rootScore) or ChessAI.evaluate(state)) / 100
    if state.turn == -1 then evalWhite = -evalWhite end
    return {
        eval = evalWhite, mate = nil, depth = profile.depth, san = nil, lan = lan,
        continuationArr = { lan },
        winChance = 50 + 50 * (2 / (1 + math.exp(-3.68208 * evalWhite)) - 1),
        text = string.format("(ChessBlox local search · depth %d · %.1fs · single move)", profile.depth, os.clock() - t0),
    }, nil
end

local ENGINE_ORDER = { "Lichess", "Stockfish", "ChessDB" }
local SOURCE_CHOICES = { "Auto", "In-game ChessBlox", "Lichess", "Stockfish", "ChessDB" }

-- Auto tries the in-game bot AI first, followed by cloud sources.
local function analyzePosition(fen, options, liveData)
    local chosen = _G.ChessAPI_Config.engineSource or "Auto"
    local autoOrder = { "Lichess", "Stockfish", "In-game ChessBlox", "ChessDB" }
    local order = {}
    if chosen ~= "Auto" then
        if chosen == "Lichess" then
            table.insert(order, "Lichess")
            for _, name in ipairs(autoOrder) do if name ~= "Lichess" then table.insert(order, name) end end
        else
            table.insert(order, chosen)
            for _, name in ipairs(autoOrder) do if name ~= chosen and name ~= "Lichess" then table.insert(order, name) end end
            table.insert(order, "Lichess")
        end
    else
        order = table.clone(autoOrder)
    end

    local errors = {}
    for _, name in ipairs(order) do
        local result, err
        if name == "In-game ChessBlox" then
            if liveData then result, err = analyzeViaGameEngine(liveData, options) else err = "live position unavailable" end
        elseif name == "Lichess" then
            result, err = analyzeViaLichess(fen, options)
        elseif name == "ChessDB" then
            result, err = analyzeViaChessDB(fen, options)
        elseif name == "Stockfish" then
            result, err = analyzeViaStockfishOnline(fen, options)
        end
        if result then return result, nil, name end
        table.insert(errors, name .. ": " .. tostring(err))
    end
    return nil, table.concat(errors, " | ")
end

local function formatAnalysis(result, turn)
    if type(result) ~= "table" then return "No analysis available" end
    local lines = { "=== Analysis ===", "Best move: " .. (result.san or result.lan or "?") }
    if tonumber(result.eval) then table.insert(lines, string.format("Evaluation: %+.2f", result.eval)) end
    if result.depth then table.insert(lines, string.format("Depth: %d", tonumber(result.depth) or 0)) end
    if tonumber(result.winChance) then table.insert(lines, string.format("Win chance (White): %.1f%%", result.winChance)) end

    if tonumber(result.mate) then
        local sideStr = (turn == 1 and "White") or (turn == -1 and "Black") or "side to move"
        local who = result.mate > 0 and string.format("%s mates", sideStr) or string.format("%s mated", sideStr)
        table.insert(lines, string.format("Mate in %d (%s)", math.abs(result.mate), who))
    end
    if result.text then table.insert(lines, result.text) end
    return table.concat(lines, "\n")
end

local function uciCode(uci)
    local p = parseUCI(uci)
    if not p then return nil end
    local from = (p.fromRank - 1) * 8 + p.fromFile
    local to   = (p.toRank - 1) * 8 + p.toFile
    return from * 100 + to
end

-- UI Loader -----------------------------------------------------------------------
local _UILibCache = nil
local function loadUILibrary()
    if _UILibCache then return _UILibCache end
    local okFetch, src = pcall(function() return game:HttpGet("https://raw.githubusercontent.com/Project-Ptolemy/ProjectUAI/main/dist/uai-ui.lua") end)
    if not okFetch or type(src) ~= "string" then return nil end
    local fn = loadstring(src)
    if not fn then return nil end
    local okRun, lib = pcall(fn)
    if okRun and lib then _UILibCache = lib; return lib end
    return nil
end

local function renderASCIIBoard(board, myColor)
    local pC = { [1]="P",[2]="N",[3]="B",[4]="R",[5]="Q",[6]="K",[-1]="p",[-2]="n",[-3]="b",[-4]="r",[-5]="q",[-6]="k" }
    local flip = (myColor == -1)
    local ranks = flip and {1,8,1} or {8,1,-1}
    local files = flip and {8,1,-1} or {1,8,1}
    local header = "  "
    for f = files[1], files[2], files[3] do header ..= " " .. string.char(96 + f) end
    header ..= "  "
    local lines = { header, "  -----------------" }
    for r = ranks[1], ranks[2], ranks[3] do
        local line = tostring(r) .. " |"
        for f = files[1], files[2], files[3] do
            line ..= " " .. (pC[board[(r - 1) * 8 + f] or 0] or ".")
        end
        line ..= " | " .. tostring(r)
        table.insert(lines, line)
    end
    table.insert(lines, "  -----------------")
    table.insert(lines, header)
    return table.concat(lines, "\n")
end

-- Main UI -------------------------------------------------------------------------
local WINDOW_ID = "chessblox-analyzer"
local _pickBoard = nil

local function createAnalysisUI()
    local UILib = loadUILibrary()
    if not UILib then
        warn("[ChessAPI] Could not load UI LIB (HTTP or loadstring unavailable).")
        return nil
    end
    local existing = UILib:GetWindow(WINDOW_ID)
    if existing then
        -- Rebuild so a re-run picks up edited script logic instead of stale closures.
        if type(existing.Destroy) == "function" then
            pcall(existing.Destroy, existing)
        elseif existing.ScreenGui then
            existing.ScreenGui:Destroy()
        end
    end

    local window = UILib:CreateWindow({
        Id = WINDOW_ID,
        Title = "Chess Analyzer",
        Subtitle = "Live position · engine lines · board hints",
        Width = 720,
        Height = 700,
        Theme = "Dark",
        Palette = "Graphite",
        Density = "Comfortable",
        Shape = "Soft",
        Typography = "Sans",
        TabHeader = "Detailed",
        GameName = "ChessBlox",
    })

    local currentFEN, currentSignature = "", ""
    local _liveAnalysisData = nil
    local lastAnalyzedSignature = ""
    local failedRetryAfter = {}
    local isAnalyzing = false
    local analysisStartedAt = nil
    local analysisToken = 0
    local lastSuggestedMove = nil
    local autoMoveDone = {}
    local dbg = { ticks = 0, analyses = 0, lastSkip = "none" }
    _G.ChessAPI_Debug = dbg

    local analysisTab = window:Tab({ Title = "Analysis", Id = "analysis" })
    local engineSection = analysisTab:Section({ Title = "Engine Analysis", Description = "Best move, evaluation, and principal variation." })
    local posSection  = analysisTab:Section({ Title = "Live Position", Description = "Your table, side to move, and current board." })
    local turnStatusLabel = posSection:Badge({ Id="turnStatus", Default="Waiting for table...", Kind="Secondary" })
    local boardLabel = posSection:Label({ Id="boardName", Text="Board: detecting..." })
    local fenBox = posSection:TextView({ Id="fenDisplay", Default="Fetching position...", Lines=2, Code=true })
    local boardDisplay = posSection:TextView({ Id="boardDisplay", Default="Board preview will appear here", Lines=8, Code=true })

    local btnSection    = analysisTab:Section({ Title = "Quick Actions", Description = "Refresh, select a board, or manage move hints." })
    local analyzeBtn, resultBox, evalBadge, engineInfo, winBar

    local function refreshBoardView(tableId, data, myColor, copyFen)
        if not data or not data.board then
            currentFEN, currentSignature = "", ""
            _activeTableId = nil
            clearMoveHighlight()
            return nil, false, ""
        end
        local fen = boardToFEN(data.board, data.turn, data.castle, data.ep, data.halfmove, data.fullmove)
        local isMyTurn = (myColor ~= nil and data.turn == myColor)
        _activeTableId = tableId
        local sig = table.concat({ tostring(tableId or 0), tostring(myColor or 0), tostring(data.turn or 0), tostring(data.status or ""), fen }, "|")

        if sig ~= currentSignature then clearMoveHighlight() end
        currentFEN, currentSignature = fen, sig
        fenBox:SetText(fen)
        turnStatusLabel:Set(string.format("%s to move · %s", (data.turn == 1) and "White" or "Black", isMyTurn and "Your turn" or "Opponent"))
        turnStatusLabel:SetKind(isMyTurn and "Success" or "Secondary")
        boardDisplay:SetText(renderASCIIBoard(data.board, myColor))
        if copyFen then pcall(function() setclipboard(fen) end) end
        return fen, isMyTurn, sig
    end

    local function showSummary(result, source)
        local evalText, kind = "—", "Secondary"
        if tonumber(result.mate) then
            evalText = string.format("M%d", math.abs(result.mate))
            kind = "Success"
        elseif tonumber(result.eval) then
            evalText = string.format("%+.2f", result.eval)
            kind = result.eval >= 0.5 and "Success" or (result.eval <= -0.5 and "Danger" or "Secondary")
        end
        evalBadge:Set(evalText)
        evalBadge:SetKind(kind)
        engineInfo:SetValue("Best move", result.lan or "—")
        engineInfo:SetValue("Depth", result.depth and tostring(result.depth) or "—")
        engineInfo:SetValue("Win chance", tonumber(result.winChance) and string.format("%.0f%%", result.winChance) or "—")
        engineInfo:SetValue("Source", tostring(source or "—"))
        winBar:Set(tonumber(result.winChance) or 0)
    end

    local function clearSummary()
        evalBadge:Set("—")
        evalBadge:SetKind("Secondary")
        engineInfo:SetValue("Best move", "—")
        engineInfo:SetValue("Depth", "—")
        engineInfo:SetValue("Win chance", "—")
        engineInfo:SetValue("Source", "—")
        winBar:Set(0)
    end

    local function runAnalysis(fenToAnalyze, sigToMark, turn, silentOnFail, legalSet, positionData, isMyTurn)
        if isAnalyzing or not fenToAnalyze then return end
        isAnalyzing = true
        analysisStartedAt = os.clock()
        dbg.analyses += 1
        analysisToken += 1
        local myToken = analysisToken

        if analyzeBtn.SetActionText then analyzeBtn:SetActionText("Analyzing...") end
        evalBadge:Set("Thinking...")
        evalBadge:SetKind("Secondary")
        resultBox:SetText("Running analysis...")

        task.spawn(function()
            local okReq, result, errMsg, source = pcall(analyzePosition, fenToAnalyze, {
                variants = _G.ChessAPI_Config.variants,
                turn = turn,
                depth = _G.ChessAPI_Config.engineDepth,
                gameBotProfile = _G.ChessAPI_Config.gameBotProfile,
                localDepth = _G.ChessAPI_Config.localDepth,
                localTime = _G.ChessAPI_Config.localTime,
            }, positionData)
            if not window.Alive then return end
            isAnalyzing = false
            analysisStartedAt = nil
            if analyzeBtn.SetActionText then analyzeBtn:SetActionText("Analyze") end
            if myToken ~= analysisToken then return end

            if okReq and result then
                if sigToMark then lastAnalyzedSignature = sigToMark; failedRetryAfter[sigToMark] = nil end
                local text = formatAnalysis(result, turn)
                local moveUci = result.lan or (result.continuationArr and result.continuationArr[1])
                if moveUci and legalSet then
                    local code = uciCode(moveUci)
                    if code and not legalSet[code] then
                        text ..= "\n\nWarning: engine move is not in the server's legal list (FEN may be off)."
                    end
                end
                resultBox:SetText(text)
                showSummary(result, source)
                lastSuggestedMove = moveUci
                if moveUci then applyMoveHighlight(moveUci) end
                if _G.ChessAPI_Config.autoMove and isMyTurn and moveUci and sigToMark and not autoMoveDone[sigToMark] then
                    autoMoveDone[sigToMark] = true
                    local played, playErr = submitMove(moveUci, legalSet)
                    if played then
                        window:Notify({ Title = "Auto Move", Content = "Played " .. tostring(moveUci) .. ".", Kind = "Success" })
                    else
                        window:Notify({ Title = "Auto Move blocked", Content = tostring(playErr), Kind = "Warning" })
                    end
                end
                if source and source ~= "Lichess" then
                    window:Notify({ Title = "Fallback engine", Content = "Lichess had no cached eval; used " .. tostring(source) .. ".", Kind = "Info" })
                end
            else
                if sigToMark then failedRetryAfter[sigToMark] = os.clock() + 15 end
                clearSummary()
                evalBadge:Set("No evaluation")
                evalBadge:SetKind("Danger")
                resultBox:SetText("Analysis failed: " .. tostring(errMsg or "unknown"))
                if not silentOnFail then window:Notify({ Title = "Analysis failed", Content = tostring(errMsg), Kind = "Warning" }) end
            end
        end)
    end

    local function refreshNow()
        local tableId, data, myColor = getCurrentTableData()
        local fen, isMyTurn, sig = refreshBoardView(tableId, data, myColor, false)
        local t = resolveTable()
        boardLabel:SetText("Board: " .. (t and t.name or "not detected") .. (t and t.squares and " (squares)" or ""))
        return fen, isMyTurn, sig, data
    end

    btnSection:Button({
        Id="fetchBtn", Text="Refresh position", ActionText="Refresh", Style="Primary",
        Callback = function() refreshNow() end,
    })
    btnSection:Button({
        Id="pickBoardBtn", Text="Select board", ActionText="Select",
        Callback = function() if _pickBoard then _pickBoard() end end,
    })
    btnSection:Button({
        Id="fixHintBtn", Text="Flip hint orientation",
        Callback = function()
            _G.ChessAPI_Config.flipHintZ = not _G.ChessAPI_Config.flipHintZ
            if lastSuggestedMove then applyMoveHighlight(lastSuggestedMove) end
            window:Notify({
                Title = "Hint orientation",
                Content = _G.ChessAPI_Config.flipHintZ and "Flipped 180 degrees" or "Normal",
                Kind = "Info",
            })
        end,
    })
    btnSection:Button({
        Id="clearHintBtn", Text="Clear hint", Style="Danger",
        Callback = function() clearMoveHighlight() end,
    })

    analyzeBtn = engineSection:Button({
        Id="analyzeBtn", Text="Analyze", ActionText="Analyze", Style = "Primary",
        Callback = function()
            local tableId, data, myColor = getCurrentTableData()
            _liveAnalysisData = data
            if data and data.board then
                local fen, _, sig = refreshBoardView(tableId, data, myColor, false)
                runAnalysis(fen, sig, data.turn, false, legalMoveSet(data), data, myColor ~= nil and data.turn == myColor)
            else
                resultBox:SetText("No live chess position found.")
            end
        end,
    })
    evalBadge = engineSection:Badge({ Id="evalBadge", Default="No evaluation", Kind="Secondary" })
    engineInfo = engineSection:KeyValue({
        Id="engineInfo",
        Items = {
            { Key = "Best move", Value = "—" },
            { Key = "Depth", Value = "—" },
            { Key = "Win chance", Value = "—" },
            { Key = "Source", Value = "—" },
        },
    })
    winBar = engineSection:Progress({ Id="winBar", Min = 0, Max = 100, Default = 0 })
    resultBox = engineSection:TextView({ Id="resultDisplay", Default="No analysis yet. Analyze the current position to get a move suggestion.", Lines=10, Code=true })

    -- Settings
    local settingsTab = window:Tab({ Title = "Engine & Settings", Id = "settings" })
    local settingsSection = settingsTab:Section({ Title = "Analysis preferences", Description = "Choose automatic analysis, hint display, and engine behavior." })
    settingsSection:Toggle({ Id="autoWatch", Text="Auto-Watch Board & Turn", Default = _G.ChessAPI_Config.autoWatch, Callback = function(v) _G.ChessAPI_Config.autoWatch = v end })
    settingsSection:Toggle({ Id="autoAnalyze", Text="Auto-Analyze On My Turn", Default = _G.ChessAPI_Config.autoAnalyze, Callback = function(v) _G.ChessAPI_Config.autoAnalyze = v end })
    settingsSection:Toggle({ Id="hintBothSides", Text="Show best-move hint on both turns", Default = _G.ChessAPI_Config.hintBothSides, Callback = function(v) _G.ChessAPI_Config.hintBothSides = v end })
    settingsSection:Toggle({ Id="autoMove", Text="Auto Move (plays only on your turn)", Default = _G.ChessAPI_Config.autoMove, Callback = function(v) _G.ChessAPI_Config.autoMove = v end })
    settingsSection:Toggle({ Id="showHint", Text="Show Best Move On Board", Default = _G.ChessAPI_Config.showMoveHint, Callback = function(v) _G.ChessAPI_Config.showMoveHint = v; if not v then clearMoveHighlight() end end })
    settingsSection:Slider({ Id="variants", Text="Variants (MultiPV)", Min=1, Max=5, Step=1, Default = _G.ChessAPI_Config.variants, Callback = function(v) _G.ChessAPI_Config.variants = math.floor(v) end })
    settingsSection:Dropdown({
        Id="engineSource", Text="Engine priority (first available)",
        Options = SOURCE_CHOICES,
        Default = _G.ChessAPI_Config.engineSource,
        Callback = function(v) _G.ChessAPI_Config.engineSource = v end,
    })
    settingsSection:Slider({ Id="engineDepth", Text="Stockfish depth", Min=6, Max=15, Step=1, Default = _G.ChessAPI_Config.engineDepth, Callback = function(v) _G.ChessAPI_Config.engineDepth = math.floor(v) end })
    local botNames = { "Pebble", "Rookie Rex", "Knightly Nia", "Bishop Bo", "Castle Cass", "Grandmaster Gus", "Robby Fisher" }
    local strengthPresets = {
        { name = "Fast (depth 4)", depth = 4, time = 3 },
        { name = "Balanced (depth 6)", depth = 6, time = 6 },
        { name = "Strong (depth 7)", depth = 7, time = 8 },
        { name = "Maximum (depth 8)", depth = 8, time = 12 },
    }
    local currentPreset = strengthPresets[3].name
    for _, preset in ipairs(strengthPresets) do
        if preset.depth == _G.ChessAPI_Config.localDepth and preset.time == _G.ChessAPI_Config.localTime then currentPreset = preset.name end
    end
    settingsSection:Dropdown({
        Id="localStrength", Text="Local engine strength",
        Options = { strengthPresets[1].name, strengthPresets[2].name, strengthPresets[3].name, strengthPresets[4].name },
        Default = currentPreset,
        Callback = function(name)
            for _, preset in ipairs(strengthPresets) do
                if preset.name == name then
                    _G.ChessAPI_Config.localDepth = preset.depth
                    _G.ChessAPI_Config.localTime = preset.time
                end
            end
        end,
    })

    -- Click-to-pick board (non-blocking, owned by the window)
    _pickBoard = function()
        local mouse = LocalPlayer:GetMouse()
        local conn
        conn = mouse.Button1Down:Connect(function()
            local target = mouse.Target
            if not target then return end
            conn:Disconnect()
            _manualBoard = target
            _tableCache = nil
            _tableCacheId = nil
            local t = resolveTable()
            boardLabel:SetText("Board: " .. (t and t.name or target.Name))
            window:Notify({ Title = "Board set", Content = t and t.name or target.Name, Kind = "Success" })
        end)
        window:Give(conn)
        window:Delay(20, function() if conn.Connected then conn:Disconnect() end end)
        window:Notify({ Title = "Pick board", Content = "Click the chess board you want to use.", Kind = "Info" })
    end

    -- Auto-watch: driven by Heartbeat so it survives the launching script returning.
    local acc = 0
    local busy = false
    local heartbeat = RunService.Heartbeat:Connect(function(dt)
        if not window.Alive then return end
        acc += dt
        local interval = math.max(0.5, tonumber(_G.ChessAPI_Config.pollInterval) or 1.5)
        if acc < interval then return end
        acc = 0
        if busy then return end
        busy = true
        if isAnalyzing and analysisStartedAt and os.clock() - analysisStartedAt > 30 then
            isAnalyzing = false
            analysisStartedAt = nil
            analysisToken += 1
            resultBox:SetText("Analysis request timed out. Try again.")
            evalBadge:Set("Timed out")
            evalBadge:SetKind("Warning")
            if analyzeBtn.SetActionText then analyzeBtn:SetActionText("Analyze") end
        end
        local ok, err = pcall(function()
            dbg.ticks += 1
            if not _G.ChessAPI_Config.autoWatch then dbg.lastSkip = "autoWatch off"; return end
            local tableId, data, myColor = getCurrentTableData()
            if not data or not data.board then dbg.lastSkip = "no table data"; return end
            _liveAnalysisData = data
            local fen, isMyTurn, sig = refreshBoardView(tableId, data, myColor, false)
            local t = resolveTable()
            boardLabel:SetText("Board: " .. (t and t.name or "not detected") .. (t and t.squares and " (squares)" or ""))
            local retryReady = (failedRetryAfter[sig] == nil) or (os.clock() >= failedRetryAfter[sig])
            if data.status ~= "playing" then dbg.lastSkip = "status " .. tostring(data.status); return end
            local shouldAnalyze = (isMyTurn and (_G.ChessAPI_Config.autoAnalyze or _G.ChessAPI_Config.autoMove))
                or (not isMyTurn and _G.ChessAPI_Config.hintBothSides)
            if not shouldAnalyze then
                dbg.lastSkip = isMyTurn and "autoAnalyze off" or "opponent hints off"
                return
            end
            if sig == lastAnalyzedSignature then dbg.lastSkip = "already analyzed"; return end
            if not retryReady then dbg.lastSkip = "retry wait"; return end
            if isAnalyzing then dbg.lastSkip = "busy"; return end
            dbg.lastSkip = "analyzing"
            runAnalysis(fen, sig, data.turn, true, legalMoveSet(data), data, isMyTurn)
        end)
        busy = false
        if not ok then warn("[ChessAPI] watch: " .. tostring(err)) end
    end)
    window:Give(heartbeat)
    window:OnDestroy(function() clearMoveHighlight() end)

    return window
end

-- API -----------------------------------------------------------------------------
_G.ChessAPI = {
    ui = createAnalysisUI,
    testLichess = function()
        local f = _G.ChessAPI.getFEN() or "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"
        local ok, resp = pcall(game.HttpGet, game, "https://lichess.org/api/cloud-eval?fen=" .. urlEncode(f) .. "&multiPv=1")
        print(extractBody(resp) or tostring(resp), ok)
    end,
    testHighlight = function(uci) return applyMoveHighlight(uci or "e2e4") end,
    playMove = function(uci)
        local _, data = getCurrentTableData()
        return submitMove(uci, data and legalMoveSet(data))
    end,
    analyzeFEN = function(fen, turn, suppliedPosition)
        local liveData = suppliedPosition
        if type(liveData) ~= "table" then
            local _, currentData = getCurrentTableData()
            liveData = currentData
        end
        return analyzePosition(fen, {
            variants = _G.ChessAPI_Config.variants,
            turn = turn or (liveData and liveData.turn) or 1,
            depth = _G.ChessAPI_Config.engineDepth,
            gameBotProfile = _G.ChessAPI_Config.gameBotProfile,
        }, liveData)
    end,
    testEngine = function()
        local _, data = getCurrentTableData()
        local fen = _G.ChessAPI.getFEN()
        if not fen then print("[ChessAPI] no position"); return end
        local turn = (data and data.turn) or 1
        local result, err, source = analyzePosition(fen, { variants = _G.ChessAPI_Config.variants, turn = turn, depth = _G.ChessAPI_Config.engineDepth, gameBotProfile = _G.ChessAPI_Config.gameBotProfile }, data)
        if result then print("[ChessAPI] " .. tostring(source) .. " -> " .. tostring(result.lan) .. " eval " .. tostring(result.eval) .. " depth " .. tostring(result.depth))
        else print("[ChessAPI] all engines failed: " .. tostring(err)) end
    end,
    clearHighlight = function() clearMoveHighlight() end,
    getFEN = function()
        local _, d = getCurrentTableData()
        return d and d.board and boardToFEN(d.board, d.turn, d.castle, d.ep, d.halfmove, d.fullmove) or nil
    end,
    findTable = function() return resolveTable() end,
    -- setBoard() with no argument starts the click picker; pass an Instance or a name.
    setBoard = function(target)
        if target == nil then
            if _pickBoard then _pickBoard(); return true end
            warn("[ChessAPI] Open the window first, then use Pick Board.")
            return false
        end
        if type(target) == "string" then
            target = workspace:FindFirstChild(target, true)
        end
        local d = describeTable(target)
        if not d then
            warn("[ChessAPI] setBoard: not a board part or table model.")
            return false
        end
        _manualBoard = target
        _tableCache = nil
        _tableCacheId = nil
        _activeTableId = nil
        print("[ChessAPI] board set to " .. d.name)
        return true
    end,
}

local _window = _G.ChessAPI.ui()
print(_window and "Chess Analyzer (UAI UI) ready." or "Chess Analyzer loaded, but the window failed to open.")
