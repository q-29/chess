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
    engineDepth     = 12,
    gameBotProfile  = 6,
    watchedTableId  = nil,   -- nil = own match, otherwise a table ID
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

local function getTableDataById(targetId)
    if targetId == nil then return nil, nil, nil end
    local ok, result = pcall(function() return GetAll:InvokeServer() end)
    if ok and type(result) == "table" then
        for tableId, data in pairs(result) do
            if type(data) == "table" and tostring(tableId) == tostring(targetId) then
                local color = nil
                if isLocalSeat(data, "white") then color = 1
                elseif isLocalSeat(data, "black") then color = -1 end
                return tonumber(tableId) or tableId, data, color
            end
        end
    end
    return nil, nil, nil
end

local function getActiveTableData()
    local watched = _G.ChessAPI_Config.watchedTableId
    if watched ~= nil then
        local tid, data, color = getTableDataById(watched)
        if data then return tid, data, color end
    end
    return getCurrentTableData()
end

local function describeSeat(data, color)
    local seat = data[color]
    if type(seat) == "table" then
        return seat.name or seat.username or seat.displayName or "?"
    elseif type(seat) == "string" then return seat end
    local top = data[color == "white" and "seatedWhite" or "seatedBlack"]
    if type(top) == "string" then return top end
    return "?"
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

-- Extended UCI parse that preserves promotion suffix (e7e8q)
local function parseUCIExtended(uci)
    if type(uci) ~= "string" or #uci < 4 then return nil end
    local fromFile = string.byte(uci:sub(1,1):lower()) - 96
    local fromRank = tonumber(uci:sub(2,2))
    local toFile   = string.byte(uci:sub(3,3):lower()) - 96
    local toRank   = tonumber(uci:sub(4,4))
    if not (fromFile and fromRank and toFile and toRank) then return nil end
    if fromFile < 1 or fromFile > 8 or toFile < 1 or toFile > 8
        or fromRank < 1 or fromRank > 8 or toRank < 1 or toRank > 8 then
        return nil
    end
    local promo = #uci >= 5 and uci:sub(5,5):lower() or nil
    if promo and not ({ n = true, b = true, r = true, q = true })[promo] then
        promo = nil
    end
    return { fromFile=fromFile, fromRank=fromRank, toFile=toFile, toRank=toRank, promo=promo }
end

-- Is (1-based) square attacked by any piece of the given color?
local function isSquareAttacked(board, sq, byWhiteAttacker)
    local f = (sq - 1) % 8 + 1
    local r = math.floor((sq - 1) / 8) + 1
    local sign = byWhiteAttacker and 1 or -1
    local function at(ff, rr)
        if ff < 1 or ff > 8 or rr < 1 or rr > 8 then return 0 end
        return board[(rr - 1) * 8 + ff] or 0
    end
    local pawnRank = byWhiteAttacker and (r - 1) or (r + 1)
    if at(f - 1, pawnRank) == PAWN * sign or at(f + 1, pawnRank) == PAWN * sign then return true end
    for _, d in ipairs({{-2,-1},{-2,1},{-1,-2},{-1,2},{1,-2},{1,2},{2,-1},{2,1}}) do
        if at(f + d[1], r + d[2]) == KNIGHT * sign then return true end
    end
    for df = -1, 1 do
        for dr = -1, 1 do
            if (df ~= 0 or dr ~= 0) and at(f + df, r + dr) == KING * sign then return true end
        end
    end
    for _, d in ipairs({{1,0},{-1,0},{0,1},{0,-1}}) do
        local ff, rr = f + d[1], r + d[2]
        while ff >= 1 and ff <= 8 and rr >= 1 and rr <= 8 do
            local p = at(ff, rr)
            if p ~= 0 then
                if p == ROOK * sign or p == QUEEN * sign then return true end
                break
            end
            ff, rr = ff + d[1], rr + d[2]
        end
    end
    for _, d in ipairs({{1,1},{1,-1},{-1,1},{-1,-1}}) do
        local ff, rr = f + d[1], r + d[2]
        while ff >= 1 and ff <= 8 and rr >= 1 and rr <= 8 do
            local p = at(ff, rr)
            if p ~= 0 then
                if p == BISHOP * sign or p == QUEEN * sign then return true end
                break
            end
            ff, rr = ff + d[1], rr + d[2]
        end
    end
    return false
end

-- Convert UCI ("g1f3", "e7e8q", "e1g1") to SAN ("Nf3", "e8=Q+", "O-O")
-- legalArray = data.legal (used for disambiguation). analyzerMate = result.mate.
local function uciToSAN(board, uci, legalArray, analyzerMate)
    local p = parseUCIExtended(uci)
    if not p then return uci end
    local from = (p.fromRank - 1) * 8 + p.fromFile
    local to   = (p.toRank - 1) * 8 + p.toFile
    local piece = board[from] or 0
    if piece == 0 then return uci end
    local absPiece = math.abs(piece)
    local isWhite  = piece > 0

    local isCastling = (absPiece == KING and math.abs(p.toFile - p.fromFile) >= 2)
    local isKingside = (p.toFile > p.fromFile)
    local target = board[to] or 0
    local san

    if isCastling then
        san = isKingside and "O-O" or "O-O-O"
    else
        local dest   = string.char(96 + p.toFile) .. tostring(p.toRank)
        local letter = ({ [1]="", [2]="N", [3]="B", [4]="R", [5]="Q", [6]="K" })[absPiece]

        local isCapture = (target ~= 0 and (target > 0) ~= isWhite)
        if absPiece == PAWN and p.fromFile ~= p.toFile and target == 0 then isCapture = true end

        local disambig = ""
        if legalArray and absPiece ~= PAWN and absPiece ~= KING then
            local hasAmbiguity, sameFile, sameRank = false, false, false
            for _, code in ipairs(legalArray) do
                if type(code) == "number" and code < 10000 then
                    local oFrom, oTo = math.floor(code / 100), code % 100
                    if oTo == to and oFrom ~= from and oFrom >= 1 and oFrom <= 64 and (board[oFrom] or 0) == piece then
                        hasAmbiguity = true
                        local oFile = (oFrom - 1) % 8 + 1
                        local oRank = math.floor((oFrom - 1) / 8) + 1
                        if oFile == p.fromFile then sameFile = true end
                        if oRank == p.fromRank then sameRank = true end
                    end
                end
            end
            if hasAmbiguity then
                if     not sameFile then disambig = string.char(96 + p.fromFile)
                elseif not sameRank then disambig = tostring(p.fromRank)
                else                     disambig = string.char(96 + p.fromFile) .. tostring(p.fromRank) end
            end
        end

        if absPiece == PAWN then
            san = (isCapture and (string.char(96 + p.fromFile) .. "x") or "") .. dest
            if p.promo then san = san .. "=" .. p.promo:upper() end
        else
            san = letter .. disambig .. (isCapture and "x" or "") .. dest
        end
    end

    -- Check / mate suffix (simulate the move)
    local promoMap = { n=KNIGHT, b=BISHOP, r=ROOK, q=QUEEN }
    local newBoard = table.clone(board)
    newBoard[from] = 0
    if isCastling then
        local kingDestFile = isKingside and 7 or 3
        local rookFromFile = isKingside and 8 or 1
        local rookDestFile = isKingside and 6 or 4
        local kingDestSq = (p.fromRank - 1) * 8 + kingDestFile
        local rookFromSq = (p.fromRank - 1) * 8 + rookFromFile
        local rookDestSq = (p.fromRank - 1) * 8 + rookDestFile
        if math.abs(newBoard[rookFromSq] or 0) == ROOK then
            newBoard[rookDestSq] = newBoard[rookFromSq]
            newBoard[rookFromSq] = 0
        end
        newBoard[kingDestSq] = piece
    else
        local promoVal = p.promo and promoMap[p.promo]
        newBoard[to] = promoVal and (isWhite and promoVal or -promoVal) or piece
        if absPiece == PAWN and p.fromFile ~= p.toFile and target == 0 then
            newBoard[to + (isWhite and -8 or 8)] = 0
        end
    end

    local oppKing = KING * (isWhite and -1 or 1)
    local kingSq
    for i = 1, 64 do if newBoard[i] == oppKing then kingSq = i; break end end
    local inCheck = kingSq and isSquareAttacked(newBoard, kingSq, isWhite) or false
    local isMateInOne = inCheck and ((isWhite and analyzerMate == 1) or (not isWhite and analyzerMate == -1))

    if isMateInOne then san = san .. "#"
    elseif inCheck then san = san .. "+" end
    return san
end

-- Board discovery -----------------------------------------------------------------
-- Real structure: Workspace.ChessTables.<TableModel>.Board  (Part, ~3.4 studs)
--                 Workspace.ChessTables.<TableModel>.Squares.<1..64> (0.375 studs)
-- The old heuristic required a part wider than 15 studs, so it never matched.
local _manualBoard = nil
local _tableCache  = nil
local _tableCacheId = nil
local _activeTableId = nil
local _onWatchChanged = nil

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
        local preferred = tablesRoot and (
            tablesRoot:FindFirstChild("ChessTable_" .. tostring(preferredTableId))
            or tablesRoot:FindFirstChild(tostring(preferredTableId))
        )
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
    local profile = ChessAI.Bots and ChessAI.Bots[profileIndex]
    if not profile then return nil, "in-game bot profile unavailable" end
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
    local bot = ChessAI.Bots[profileIndex]
    return {
        eval = evalWhite, mate = nil, depth = bot.depth, san = nil, lan = lan,
        continuationArr = { lan },
        winChance = 50 + 50 * (2 / (1 + math.exp(-3.68208 * evalWhite)) - 1),
        text = string.format("(ChessBlox built-in bot AI · %s · depth %d; %.2fs · single move)", bot.name, bot.depth, os.clock() - t0),
    }, nil
end

local ENGINE_ORDER = { "Lichess", "Stockfish", "ChessDB" }
local SOURCE_CHOICES = { "Auto", "In-game ChessBlox", "Lichess", "Stockfish", "ChessDB" }

-- Auto tries the in-game bot AI first, followed by cloud sources.
local function analyzePosition(fen, options, liveData)
    local chosen = _G.ChessAPI_Config.engineSource or "Auto"
    local autoOrder = { "Lichess", "In-game ChessBlox", "Stockfish", "ChessDB" }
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
    local dbg = { ticks = 0, analyses = 0, lastSkip = "none" }
    _G.ChessAPI_Debug = dbg

    local analysisTab = window:Tab({ Title = "Analysis", Id = "analysis" })
    local engineSection = analysisTab:Section({ Title = "Engine Analysis", Description = "Best move, evaluation, and principal variation." })
    local posSection  = analysisTab:Section({ Title = "Live Position", Description = "Your table, side to move, and current board." })
    local turnStatusLabel = posSection:Badge({ Id="turnStatus", Default="Waiting for table...", Kind="Secondary" })
    local boardLabel = posSection:Label({ Id="boardName", Text="Board: detecting..." })
    local fenBox = posSection:TextView({ Id="fenDisplay", Default="Fetching position...", Lines=2, Code=true })
    local boardDisplay = posSection:TextView({ Id="boardDisplay", Default="Board preview will appear here", Lines=8, Code=true })

    local refreshNow
    local analyzeBtn, resultBox, evalBadge, engineInfo, winBar

    local function resetWatchState()
        lastAnalyzedSignature = ""
        lastSuggestedMove = nil
        failedRetryAfter = {}
        analysisToken += 1
        isAnalyzing = false
        analysisStartedAt = nil
        if analyzeBtn and analyzeBtn.SetActionText then analyzeBtn:SetActionText("Analyze") end
        _tableCache = nil
        _tableCacheId = nil
        _activeTableId = nil
        clearMoveHighlight()
        if refreshNow then refreshNow() end
    end
    _onWatchChanged = resetWatchState

    local function sortTableIds(ids)
        table.sort(ids, function(a, b)
            local na, nb = tonumber(a), tonumber(b)
            if na and nb then return na < nb end
            return tostring(a) < tostring(b)
        end)
    end

    local function buildTableChoices()
        local choices = { "My match" }
        local ok, result = pcall(function() return GetAll:InvokeServer() end)
        if ok and type(result) == "table" then
            local entries = {}
            for tableId, data in pairs(result) do
                if type(data) == "table" then
                    table.insert(entries, { id = tostring(tableId), data = data })
                end
            end
            table.sort(entries, function(a, b)
                local na, nb = tonumber(a.id), tonumber(b.id)
                if na and nb then return na < nb end
                return a.id < b.id
            end)
            for _, item in ipairs(entries) do
                table.insert(choices, string.format("%s: %s vs %s",
                    item.id, describeSeat(item.data, "white"), describeSeat(item.data, "black")))
            end
        end
        return choices
    end

    local matchSection = analysisTab:Section({
        Title = "Watch Match",
        Description = "Spectate any active table. Auto-analysis runs on every position change.",
    })
    local initialChoices = buildTableChoices()
    local initialDefault = "My match"
    if _G.ChessAPI_Config.watchedTableId ~= nil then
        local prefix = tostring(_G.ChessAPI_Config.watchedTableId) .. ":"
        for _, choice in ipairs(initialChoices) do
            if choice:sub(1, #prefix) == prefix then
                initialDefault = choice
                break
            end
        end
    end
    local dropdownReady = false
    local watchDropdown = matchSection:Dropdown({
        Id = "watchTable",
        Text = "Active matches",
        Options = initialChoices,
        Default = initialDefault,
        Callback = function(v)
            if not dropdownReady then return end
            if not v or v == "My match" then
                _G.ChessAPI_Config.watchedTableId = nil
            else
                local id = v:match("^([^:]+):")
                _G.ChessAPI_Config.watchedTableId = id and (tonumber(id) or id) or nil
            end
            resetWatchState()
        end,
    })
    dropdownReady = true
    matchSection:Button({
        Id = "refreshTables", Text = "Refresh table list",
        Callback = function()
            local choices = buildTableChoices()
            if type(watchDropdown.SetOptions) == "function" then
                pcall(function() watchDropdown:SetOptions(choices) end)
            else
                print("[ChessAPI] Active tables:\n  " .. table.concat(choices, "\n  "))
                window:Notify({ Title = "Table list (console)", Content = tostring(#choices) .. " entries printed", Kind = "Info" })
            end
        end,
    })
    matchSection:Button({
        Id = "cycleMatch", Text = "Cycle to next match",
        Callback = function()
            local ok, result = pcall(function() return GetAll:InvokeServer() end)
            if not ok or type(result) ~= "table" then return end
            local ids = {}
            for id, data in pairs(result) do
                if type(data) == "table" then table.insert(ids, tostring(id)) end
            end
            if #ids == 0 then
                window:Notify({ Title = "No active tables", Content = "No chess tables returned by server.", Kind = "Warning" })
                return
            end
            sortTableIds(ids)
            local current = tostring(_G.ChessAPI_Config.watchedTableId or "")
            local idx = 1
            for i, id in ipairs(ids) do if id == current then idx = i % #ids + 1; break end end
            _G.ChessAPI_Config.watchedTableId = tonumber(ids[idx]) or ids[idx]
            resetWatchState()
            window:Notify({ Title = "Now watching", Content = "Table " .. ids[idx], Kind = "Success" })
        end,
    })
    matchSection:Button({
        Id = "watchOwn", Text = "Watch my match",
        Callback = function()
            _G.ChessAPI_Config.watchedTableId = nil
            resetWatchState()
        end,
    })

    local btnSection    = analysisTab:Section({ Title = "Quick Actions", Description = "Refresh, select a board, or manage move hints." })

    local function refreshBoardView(tableId, data, myColor, copyFen)
        if not data or not data.board then
            currentFEN, currentSignature = "", ""
            _activeTableId = nil
            clearMoveHighlight()
            turnStatusLabel:Set("Waiting for table...")
            turnStatusLabel:SetKind("Secondary")
            fenBox:SetText("Waiting for live position...")
            boardDisplay:SetText("Board preview will appear here")
            return nil, false, ""
        end
        local fen = boardToFEN(data.board, data.turn, data.castle, data.ep, data.halfmove, data.fullmove)
        local isMyTurn = (myColor ~= nil and data.turn == myColor)
        _activeTableId = tableId
        local sig = table.concat({ tostring(tableId or 0), tostring(myColor or 0), tostring(data.turn or 0), tostring(data.status or ""), fen }, "|")

        if sig ~= currentSignature then clearMoveHighlight() end
        currentFEN, currentSignature = fen, sig
        fenBox:SetText(fen)
        local statusSuffix = isMyTurn and "Your turn"
            or (myColor and "Opponent")
            or "Spectating"
        turnStatusLabel:Set(string.format("%s to move · %s", (data.turn == 1) and "White" or "Black", statusSuffix))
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
        engineInfo:SetValue("Best move", result.san or result.lan or "—")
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

    local function runAnalysis(fenToAnalyze, sigToMark, turn, silentOnFail, legalSet, positionData)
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
            }, positionData)
            if not window.Alive then return end
            if myToken ~= analysisToken then return end
            isAnalyzing = false
            analysisStartedAt = nil
            if analyzeBtn.SetActionText then analyzeBtn:SetActionText("Analyze") end

            if okReq and result then
                -- Convert the best move to SAN for display
                local moveUci = result.lan or (result.continuationArr and result.continuationArr[1])
                if moveUci and positionData and positionData.board then
                    result.san = uciToSAN(positionData.board, moveUci, positionData.legal, tonumber(result.mate))
                end
                result.lan = moveUci
                if sigToMark then lastAnalyzedSignature = sigToMark; failedRetryAfter[sigToMark] = nil end
                local text = formatAnalysis(result, turn)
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

    refreshNow = function()
        local tableId, data, myColor = getActiveTableData()
        local fen, isMyTurn, sig = refreshBoardView(tableId, data, myColor, false)
        local t = resolveTable(tableId)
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
            local tableId, data, myColor = getActiveTableData()
            _liveAnalysisData = data
            if data and data.board then
                local fen, _, sig = refreshBoardView(tableId, data, myColor, false)
                runAnalysis(fen, sig, data.turn, false, legalMoveSet(data), data)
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
    settingsSection:Dropdown({
        Id="gameBotProfile", Text="In-game AI strength",
        Options = botNames,
        Default = botNames[math.clamp(math.floor(_G.ChessAPI_Config.gameBotProfile or 6), 1, #botNames)],
        Callback = function(name)
            for i, botName in ipairs(botNames) do if botName == name then _G.ChessAPI_Config.gameBotProfile = i break end end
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
            local tableId, data, myColor = getActiveTableData()
            if not data or not data.board then dbg.lastSkip = "no table data"; return end
            _liveAnalysisData = data
            local fen, isMyTurn, sig = refreshBoardView(tableId, data, myColor, false)
            local t = resolveTable(tableId)
            boardLabel:SetText("Board: " .. (t and t.name or "not detected") .. (t and t.squares and " (squares)" or ""))
            local retryReady = (failedRetryAfter[sig] == nil) or (os.clock() >= failedRetryAfter[sig])
            local watching = _G.ChessAPI_Config.watchedTableId ~= nil
            if not isMyTurn and not watching then dbg.lastSkip = "not my turn"; return end
            if not _G.ChessAPI_Config.autoAnalyze then dbg.lastSkip = "autoAnalyze off"; return end
            if data.status ~= "playing" then dbg.lastSkip = "status " .. tostring(data.status); return end
            if sig == lastAnalyzedSignature then dbg.lastSkip = "already analyzed"; return end
            if not retryReady then dbg.lastSkip = "retry wait"; return end
            if isAnalyzing then dbg.lastSkip = "busy"; return end
            dbg.lastSkip = "analyzing"
            runAnalysis(fen, sig, data.turn, true, legalMoveSet(data), data)
        end)
        busy = false
        if not ok then warn("[ChessAPI] watch: " .. tostring(err)) end
    end)
    window:Give(heartbeat)
    window:OnDestroy(function()
        if _onWatchChanged == resetWatchState then _onWatchChanged = nil end
        clearMoveHighlight()
    end)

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
    analyzeFEN = function(fen, turn, suppliedPosition)
        local liveData = suppliedPosition
        if type(liveData) ~= "table" then
            local _, currentData = getActiveTableData()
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
        local _, data = getActiveTableData()
        local fen = _G.ChessAPI.getFEN()
        if not fen then print("[ChessAPI] no position"); return end
        local turn = (data and data.turn) or 1
        local result, err, source = analyzePosition(fen, { variants = _G.ChessAPI_Config.variants, turn = turn, depth = _G.ChessAPI_Config.engineDepth, gameBotProfile = _G.ChessAPI_Config.gameBotProfile }, data)
        if result then
            local moveUci = result.lan or (result.continuationArr and result.continuationArr[1])
            local san = (moveUci and data and data.board) and uciToSAN(data.board, moveUci, data.legal, tonumber(result.mate)) or moveUci
            print("[ChessAPI] " .. tostring(source) .. " -> " .. tostring(san) .. " eval " .. tostring(result.eval) .. " depth " .. tostring(result.depth))
        else print("[ChessAPI] all engines failed: " .. tostring(err)) end
    end,
    clearHighlight = function() clearMoveHighlight() end,
    getFEN = function()
        local _, d = getActiveTableData()
        return d and d.board and boardToFEN(d.board, d.turn, d.castle, d.ep, d.halfmove, d.fullmove) or nil
    end,
    findTable = function() return resolveTable(_activeTableId) end,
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
    listTables = function()
        local ok, result = pcall(function() return GetAll:InvokeServer() end)
        if not ok or type(result) ~= "table" then
            print("[ChessAPI] Could not fetch tables")
            return {}
        end
        local list = {}
        for tableId, data in pairs(result) do
            if type(data) == "table" then
                local entry = {
                    id      = tonumber(tableId) or tableId,
                    white   = describeSeat(data, "white"),
                    black   = describeSeat(data, "black"),
                    turn    = data.turn,
                    status  = data.status,
                }
                table.insert(list, entry)
            end
        end
        table.sort(list, function(a, b)
            local na, nb = tonumber(a.id), tonumber(b.id)
            if na and nb then return na < nb end
            return tostring(a.id) < tostring(b.id)
        end)
        for _, entry in ipairs(list) do
            print(string.format("[ChessAPI] Table %s  W:%s  B:%s  turn:%s  status:%s",
                tostring(entry.id), entry.white, entry.black,
                tostring(entry.turn), tostring(entry.status)))
        end
        return list
    end,
    watchTable = function(tableId)
        if tableId == nil or tableId == "" or tableId == "my" then
            _G.ChessAPI_Config.watchedTableId = nil
            if _onWatchChanged then
                _onWatchChanged()
            else
                _tableCache, _tableCacheId, _activeTableId = nil, nil, nil
                clearMoveHighlight()
            end
            print("[ChessAPI] Watching own match")
            return true
        end
        local tid = getTableDataById(tableId)
        if tid == nil then
            print("[ChessAPI] No such table: " .. tostring(tableId) .. " (use listTables())")
            return false
        end
        _G.ChessAPI_Config.watchedTableId = tid
        if _onWatchChanged then
            _onWatchChanged()
        else
            _tableCache, _tableCacheId, _activeTableId = nil, nil, nil
            clearMoveHighlight()
        end
        print("[ChessAPI] Now watching table " .. tostring(tid))
        return true
    end,
    unwatch = function()
        _G.ChessAPI_Config.watchedTableId = nil
        if _onWatchChanged then
            _onWatchChanged()
        else
            _tableCache, _tableCacheId, _activeTableId = nil, nil, nil
            clearMoveHighlight()
        end
        print("[ChessAPI] Watching own match")
    end,
    toSAN = function(uciMove)
        local _, data = getActiveTableData()
        if not data or not data.board then
            print("[ChessAPI] No live board")
            return uciMove
        end
        return uciToSAN(data.board, uciMove, data.legal)
    end,
}

local _window = _G.ChessAPI.ui()
print(_window and "Chess Analyzer (UAI UI) ready." or "Chess Analyzer loaded, but the window failed to open.")
