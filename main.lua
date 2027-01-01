local TOKEN_URL = "https://ngw.devices.sberbank.ru:9443/api/v2/oauth"
local CHAT_URL = "https://api.giga.chat/v1/chat/completions"
local DEFAULT_FAST = "GigaChat-3-Lightning"
local DEFAULT_EXPERT = "GigaChat-3-Ultra"

local KNOWN = {
  auto = true,
  ["GigaChat-2"] = true,
  ["GigaChat-2-Pro"] = true,
  ["GigaChat-2-Max"] = true,
  ["GigaChat-3-Lightning"] = true,
  ["GigaChat-3-Pro"] = true,
  ["GigaChat-3-Ultra"] = true,
}

local FAST_MODELS = {
  ["GigaChat-2"] = true,
  ["GigaChat-3-Lightning"] = true,
}

local EXPERT_MODELS = {
  choose = true,
  ["GigaChat-3-Pro"] = true,
  ["GigaChat-3-Ultra"] = true,
}

-- GigaChat-2-Pro в авто не участвует: остаётся только ручной выбор.
local FALLBACK = {
  ["GigaChat-3-Ultra"] = { "GigaChat-3-Pro", "GigaChat-2-Max", "GigaChat-3-Lightning", "GigaChat-2" },
  ["GigaChat-3-Pro"] = { "GigaChat-2-Max", "GigaChat-3-Lightning", "GigaChat-2" },
  ["GigaChat-2-Max"] = { "GigaChat-3-Lightning", "GigaChat-2" },
  ["GigaChat-2-Pro"] = { "GigaChat-2" },
  ["GigaChat-3-Lightning"] = { "GigaChat-2" },
  ["GigaChat-2"] = { "GigaChat-3-Lightning" },
}

local BUDGET_MS = 18000
local STOP_INTENT_BUDGET_MS = 8500
local REPHRASE_BUDGET_MS = 3500
local RETRY_MIN_MS = 1500
local FALLBACK_MIN_MS = 3500
local FRESH_TOKEN_MS = 60000
local MAX_STATES = 64
local FAST_CAP_MS = 5000

local cache = { token = nil, expires_at = 0, fetched_at = 0 }
local states = {}
local state_order = {}
local call_seq = 0
local turn = { text = "", model = "" }
local pending = { active = false, question = "", answer = "" }

local function deadline_in(ms)
  return jarvis.now() + ms
end

local function left_ms(deadline)
  return deadline - jarvis.now()
end

local function forget_states()
  states = {}
  state_order = {}
end

local function trim_states()
  while #state_order > MAX_STATES do
    local oldest = table.remove(state_order, 1)
    states[oldest] = nil
  end
end

local function fetch_or_error(url, options, context)
  local ok, response = pcall(jarvis.fetch, url, options)
  if not ok then
    error(context .. ": " .. tostring(response))
  end
  return response
end

local function rand_nibble()
  if type(jarvis.random) == "function" then
    return jarvis.random(0, 15)
  end
  return math.random(0, 15)
end

local function request_id()
  return (string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx", "[xy]", function(c)
    local r = rand_nibble()
    if c == "y" then
      r = (r % 4) + 8
    end
    return string.format("%x", r)
  end))
end

local function token_alive()
  return cache.token and cache.expires_at > (jarvis.now() + 30000)
end

local function token_is_fresh()
  return cache.token ~= nil and (jarvis.now() - (cache.fetched_at or 0)) < FRESH_TOKEN_MS
end

local function acquire_token(deadline, reserve_ms)
  if token_alive() then
    return cache.token
  end

  local key = jarvis.settings.gigachat_auth_key or ""
  if key == "" then
    error("Укажите ключ авторизации GigaChat")
  end

  local scope = jarvis.settings.gigachat_scope or "GIGACHAT_API_PERS"
  local wait = math.min(6000, left_ms(deadline) - (reserve_ms or RETRY_MIN_MS))
  if wait < 1000 then
    error("GigaChat: не хватает времени на авторизацию")
  end
  local resp = fetch_or_error(TOKEN_URL, {
    method = "POST",
    timeout_ms = wait,
    headers = {
      ["Content-Type"] = "application/x-www-form-urlencoded",
      ["Accept"] = "application/json",
      ["RqUID"] = request_id(),
      ["Authorization"] = "Basic " .. key,
    },
    body = "scope=" .. jarvis.urlencode(scope),
  }, "GigaChat OAuth")

  if not resp.ok then
    error("GigaChat OAuth HTTP " .. tostring(resp.status))
  end

  local ok_json, data = pcall(jarvis.json.decode, resp.body)
  if not ok_json or type(data) ~= "table" or not data.access_token then
    error("GigaChat OAuth не вернул токен")
  end

  local now = jarvis.now()
  local expires_at = tonumber(data.expires_at) or 0
  if expires_at > 1000000000000 then
    cache.expires_at = expires_at
  elseif expires_at > 0 then
    cache.expires_at = expires_at * 1000
  else
    cache.expires_at = now + 25 * 60 * 1000
  end
  cache.token = data.access_token
  cache.fetched_at = now
  return cache.token
end

local function is_json_object(value)
  if type(value) ~= "table" then
    return false
  end
  local k = next(value)
  return k == nil or type(k) == "string"
end

local function as_object(value)
  if is_json_object(value) then
    return value
  end
  if type(value) == "table" then
    return { result = value }
  end
  if type(value) == "string" and value ~= "" then
    local ok, decoded = pcall(jarvis.json.decode, value)
    if ok then
      if is_json_object(decoded) then
        return decoded
      end
      return { result = decoded }
    end
  end
  return {}
end

local function as_json_object_string(value)
  if is_json_object(value) then
    return jarvis.json.encode(value)
  end
  if type(value) == "table" then
    return jarvis.json.encode({ result = value })
  end
  if type(value) == "string" and value ~= "" then
    local ok, decoded = pcall(jarvis.json.decode, value)
    if ok then
      if is_json_object(decoded) then
        return value
      end
      return jarvis.json.encode({ result = decoded })
    end
    return jarvis.json.encode({ result = value })
  end
  return "{}"
end

local function clean_schema(node, depth)
  if type(node) ~= "table" or (depth or 0) > 5 then
    return node
  end
  local out = {}
  for k, v in pairs(node) do
    if (k == "required" or k == "enum") and type(v) == "table" and next(v) == nil then
    elseif k == "properties" and type(v) == "table" then
      local props = {}
      for pk, pv in pairs(v) do
        props[pk] = clean_schema(pv, (depth or 0) + 1)
      end
      out[k] = props
    elseif k == "items" and type(v) == "table" then
      out[k] = clean_schema(v, (depth or 0) + 1)
    else
      out[k] = v
    end
  end
  return out
end

local function functions_from_tools(tools)
  local functions = {}
  if type(tools) ~= "table" then
    return functions
  end
  for _, tool in ipairs(tools) do
    local fn = tool["function"] or tool
    if type(fn) == "table" and type(fn.name) == "string" and fn.name ~= "" then
      local params = fn.parameters
      if type(params) == "table" then
        params = clean_schema(params, 0)
      else
        params = { type = "object", properties = {} }
      end
      functions[#functions + 1] = {
        name = fn.name,
        description = fn.description or "",
        parameters = params,
      }
    end
  end
  return functions
end

local function convert_messages(messages)
  local out = {}
  local names = {}
  if type(messages) ~= "table" then
    return out
  end
  for _, msg in ipairs(messages) do
    local role = msg.role
    if role == "tool" then
      local call_id = msg.tool_call_id or ""
      local info = states[call_id] or {}
      out[#out + 1] = {
        role = "function",
        name = info.name or names[call_id] or "",
        content = as_json_object_string(msg.content),
      }
    elseif role == "assistant" and type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
      local call = msg.tool_calls[1]
      local fn = call["function"] or {}
      local call_id = call.id or ""
      local name = fn.name or ""
      names[call_id] = name
      local item = {
        role = "assistant",
        content = type(msg.content) == "string" and msg.content or "",
        function_call = {
          name = name,
          arguments = as_object(fn.arguments),
        },
      }
      local state = states[call_id]
      if state and state.functions_state_id then
        item.functions_state_id = state.functions_state_id
      end
      out[#out + 1] = item
    else
      out[#out + 1] = {
        role = role,
        content = type(msg.content) == "string" and msg.content or "",
      }
    end
  end
  return out
end

local function last_user_text(messages)
  if type(messages) ~= "table" then
    return ""
  end
  for i = #messages, 1, -1 do
    local msg = messages[i]
    if type(msg) == "table" and msg.role == "user" and type(msg.content) == "string" then
      return msg.content
    end
  end
  return ""
end

local function last_role(messages)
  if type(messages) ~= "table" or #messages == 0 then
    return ""
  end
  local msg = messages[#messages]
  if type(msg) == "table" then
    return msg.role or ""
  end
  return ""
end

local function saved_model()
  local model = jarvis.settings.model
  if type(model) ~= "string" or model == "" then
    model = jarvis.settings.gigachat_model
  end
  if type(model) ~= "string" or model == "" then
    return "auto"
  end
  return model
end

local function setting_text(key, fallback)
  local value = jarvis.settings and jarvis.settings[key]
  if type(value) == "string" and value ~= "" then
    return value
  end
  return fallback
end

local function fast_model()
  local model = setting_text("fast_model", DEFAULT_FAST)
  if FAST_MODELS[model] then
    return model
  end
  return DEFAULT_FAST
end

local function expert_setting()
  local model = setting_text("expert_model", DEFAULT_EXPERT)
  if EXPERT_MODELS[model] then
    return model
  end
  return DEFAULT_EXPERT
end

local function offer_enabled()
  local value = jarvis.settings and jarvis.settings.offer_detail
  return value ~= false and value ~= "false" and value ~= 0
end

local function expert_wait_ms()
  local seconds = tonumber(jarvis.settings and jarvis.settings.expert_wait_s) or 8
  if seconds < 4 then
    seconds = 4
  elseif seconds > 12 then
    seconds = 12
  end
  return math.floor(seconds * 1000)
end

local function classify_call_kind(messages, functions_count)
  if functions_count > 0 or type(messages) ~= "table" or #messages ~= 2 then
    return "dialog"
  end
  local first = messages[1]
  local second = messages[2]
  if type(first) ~= "table" or type(second) ~= "table" then
    return "dialog"
  end
  if first.role ~= "system" or second.role ~= "user" then
    return "dialog"
  end
  local user_text = type(second.content) == "string" and second.content or ""
  if string.find(user_text, "Фраза пользователя:", 1, true) == 1 then
    return "stop_intent"
  end
  local sys_text = type(first.content) == "string" and first.content or ""
  if #sys_text > 0 and #sys_text < 1200 then
    return "rephrase"
  end
  return "dialog"
end

local function ascii_lower(text)
  return (string.gsub(text, "[A-Z]", function(ch)
    return string.char(string.byte(ch) + 32)
  end))
end

local function norm_text(text)
  if type(jarvis.norm) == "function" then
    return jarvis.norm(text or "")
  end
  return ascii_lower(text or "")
end

local function has_phrase(norm, phrase)
  return string.find(" " .. norm .. " ", " " .. phrase .. " ", 1, true) ~= nil
    or string.find(norm, phrase, 1, true) ~= nil
end

local function looks_like_offer(text)
  local norm = norm_text(text)
  return string.find(norm, "подробнее", 1, true) ~= nil
end

local function wants_detail(text)
  if not pending.active or not offer_enabled() then
    return false
  end
  local norm = norm_text(text)
  if norm == "" then
    return false
  end
  local length = utf8 and utf8.len(norm) or #norm
  if length > 42 then
    return false
  end
  if norm == "да" or norm == "давай" or norm == "ага" or norm == "угу" then
    return true
  end
  return has_phrase(norm, "подробнее")
    or has_phrase(norm, "перепроверь")
    or has_phrase(norm, "получше")
    or has_phrase(norm, "эксперт")
end

local function expert_function()
  local properties = {}
  if expert_setting() == "choose" then
    properties.level = {
      type = "string",
      enum = { "pro", "ultra" },
      description = "pro, если хватит GigaChat 3 Pro; ultra для самого сложного разбора",
    }
  end
  return {
    name = "consult_expert",
    description = "Вызови, если нужен сложный разбор, несколько шагов рассуждения или специальные знания. Для простого факта, короткой команды и обычного ответа не вызывай.",
    parameters = { type = "object", properties = properties },
  }
end

local function with_route_hint(messages)
  local out = convert_messages(messages)
  local hint = " Сначала ответь сам, если вопрос простой или это команда колонки. Если нужен сложный разбор, не пиши длинный ответ, а вызови consult_expert."
  if offer_enabled() then
    hint = hint .. " Если короткого ответа достаточно, но тему можно разобрать глубже, ответь коротко и спроси: «Разобрать подробнее?»"
  end
  if #out > 0 and out[1].role == "system" then
    out[1] = { role = "system", content = (out[1].content or "") .. hint }
  else
    table.insert(out, 1, { role = "system", content = hint })
  end
  return out
end

local function expert_messages(messages, detail)
  local out = convert_messages(messages)
  local hint = " Ты эксперт. Ответь по существу, коротко и вслух. Команду колонки не повторяй, если она уже выполнена."
  if detail and pending.question ~= "" then
    hint = hint .. " Хозяин просит разобрать подробнее. Предыдущий вопрос: " .. pending.question
    if pending.answer ~= "" then
      hint = hint .. " Короткий ответ уже был: " .. pending.answer
    end
  end
  if #out > 0 and out[1].role == "system" then
    out[1] = { role = "system", content = (out[1].content or "") .. hint }
  else
    table.insert(out, 1, { role = "system", content = hint })
  end
  return out
end

local function pick_expert(call)
  local choice = expert_setting()
  if choice ~= "choose" then
    return choice
  end
  local level = as_object(call and call.arguments).level
  if level == "pro" then
    return "GigaChat-3-Pro"
  end
  return DEFAULT_EXPERT
end

local function model_unavailable(resp, allow_forbidden)
  if resp.timeout then
    return true
  end
  local status = tonumber(resp.status) or 0
  if status == 0 or status == 402 or status == 404 or status == 429
    or status == 500 or status == 502 or status == 503 or status == 504 then
    return true
  end
  if allow_forbidden and status == 403 then
    return true
  end
  if status == 400 or status == 422 then
    local body = ascii_lower(resp.body or "")
    if string.find(body, "function", 1, true) ~= nil or string.find(body, "schema", 1, true) ~= nil then
      return false
    end
    return string.find(body, "model", 1, true) ~= nil
      or string.find(body, "limit", 1, true) ~= nil
      or string.find(body, "quota", 1, true) ~= nil
  end
  return false
end

local function chat_once(token, payload, timeout_ms)
  local ok, resp = pcall(jarvis.fetch, CHAT_URL, {
    method = "POST",
    timeout_ms = timeout_ms,
    headers = {
      ["Authorization"] = "Bearer " .. token,
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    },
    body = jarvis.json.encode(payload),
  })
  if not ok then
    return {
      ok = false,
      status = 0,
      timeout = true,
      body = tostring(resp),
    }
  end
  return resp
end

local function remember_call(message)
  call_seq = call_seq + 1
  local call_id = "giga_" .. tostring(call_seq)
  local call = message.function_call
  states[call_id] = {
    name = call.name,
    functions_state_id = message.functions_state_id,
  }
  state_order[#state_order + 1] = call_id
  trim_states()
  return {
    text = type(message.content) == "string" and message.content or "",
    tool_calls = {
      {
        id = call_id,
        name = call.name,
        arguments = as_json_object_string(call.arguments),
      },
    },
  }
end

local function requested_model(request)
  local wanted = request.model
  if type(wanted) ~= "string" or wanted == "" then
    wanted = saved_model()
  end
  if not KNOWN[wanted] then
    wanted = "auto"
  end
  return wanted
end

local function ask(token, model, messages, functions, deadline, reserve_ms, cap_ms, call_kind)
  local payload = {
    model = model,
    messages = messages,
    temperature = 0.4,
    max_tokens = 512,
  }
  if functions and #functions > 0 then
    payload.functions = functions
    payload.function_call = "auto"
  end

  local wait = math.min(cap_ms, left_ms(deadline) - (reserve_ms or 100))
  if wait < 1000 then
    error("GigaChat: не хватает времени на запрос")
  end

  local resp = chat_once(token, payload, wait)
  local retried_auth = false
  if resp.status == 401 or (resp.status == 403 and not token_is_fresh()) then
    cache.token, cache.expires_at, cache.fetched_at = nil, 0, 0
    token = acquire_token(deadline, reserve_ms)
    retried_auth = true
    wait = math.min(cap_ms, left_ms(deadline) - (reserve_ms or 100))
    if wait < 1000 then
      error("GigaChat: не хватает времени на повторный запрос")
    end
    resp = chat_once(token, payload, wait)
  end

  local allow_forbidden = retried_auth or token_is_fresh()
  if not resp.ok and model_unavailable(resp, allow_forbidden) then
    local chain = FALLBACK[model] or {}
    for _, next_model in ipairs(chain) do
      local left = left_ms(deadline) - (reserve_ms or 100)
      local min_needed = call_kind == "dialog" and FALLBACK_MIN_MS or 1200
      if left < min_needed then
        jarvis.log("GigaChat: на запасную модель времени не осталось")
        break
      end
      jarvis.log("GigaChat " .. model .. " недоступна, пробую " .. next_model)
      payload.model = next_model
      resp = chat_once(token, payload, math.min(cap_ms, left))
      if resp.ok then
        model = next_model
        break
      end
      if not model_unavailable(resp, true) then
        break
      end
      model = next_model
    end
  end

  if not resp.ok then
    if resp.timeout then
      error("GigaChat chat: " .. tostring(resp.body or "превышено время ожидания"))
    end
    error("GigaChat HTTP " .. tostring(resp.status) .. ": " .. string.sub(resp.body or "", 1, 180))
  end

  jarvis.log("GigaChat model=" .. model)
  jarvis.status("Сейчас " .. model)

  local ok_json, data = pcall(jarvis.json.decode, resp.body)
  if not ok_json or type(data) ~= "table" then
    error("GigaChat вернул не JSON")
  end
  local message = data.choices and data.choices[1] and data.choices[1].message
  if not message then
    error("GigaChat вернул пустой ответ")
  end
  return token, model, message
end

local function finish_message(message, model, user_text, allow_offer)
  turn.text = user_text
  turn.model = model
  local call = message.function_call
  if type(call) == "table" and type(call.name) == "string" and call.name ~= "" then
    pending.active = false
    return remember_call(message)
  end
  local content = message.content
  if type(content) ~= "string" or content == "" then
    error("GigaChat вернул пустое сообщение")
  end
  if allow_offer and looks_like_offer(content) then
    pending.active = true
    pending.question = user_text
    pending.answer = content
  else
    pending.active = false
  end
  return content
end

local function chat(request)
  local functions = functions_from_tools(request.tools)
  local call_kind = classify_call_kind(request.messages, #functions)

  local budget_ms = BUDGET_MS
  local primary_cap_ms = 9000
  local reserve_ms = RETRY_MIN_MS
  if call_kind == "rephrase" then
    budget_ms = REPHRASE_BUDGET_MS
    primary_cap_ms = 2800
    reserve_ms = 500
  elseif call_kind == "stop_intent" then
    budget_ms = STOP_INTENT_BUDGET_MS
    primary_cap_ms = 6000
    reserve_ms = 1000
  end

  local deadline = deadline_in(budget_ms)
  local token = acquire_token(deadline, reserve_ms)
  local wanted = requested_model(request)
  local user_text = last_user_text(request.messages)
  local role = last_role(request.messages)
  local auto = wanted == "auto"
  local tool_follow = (role == "tool" or role == "function") and turn.model ~= "" and turn.text == user_text

  if not auto or call_kind ~= "dialog" then
    local model = auto and fast_model() or wanted
    local _, used, message = ask(token, model, convert_messages(request.messages), functions,
      deadline, reserve_ms, primary_cap_ms, call_kind)
    return finish_message(message, used, user_text, false)
  end

  if wants_detail(user_text) and not tool_follow then
    local expert = expert_setting()
    if expert == "choose" then
      expert = DEFAULT_EXPERT
    end
    local _, used, message = ask(token, expert, expert_messages(request.messages, true), functions,
      deadline, reserve_ms, expert_wait_ms(), call_kind)
    pending.active = false
    return finish_message(message, used, user_text, false)
  end

  if not tool_follow then
    pending.active = false
  end

  local model = fast_model()
  local routed = true
  if tool_follow then
    model = turn.model
    routed = model == fast_model() or FAST_MODELS[model] == true
  end

  local messages = convert_messages(request.messages)
  local call_functions = functions
  local cap = primary_cap_ms
  if routed then
    messages = with_route_hint(request.messages)
    call_functions = {}
    for _, fn in ipairs(functions) do
      call_functions[#call_functions + 1] = fn
    end
    call_functions[#call_functions + 1] = expert_function()
    cap = math.min(FAST_CAP_MS, primary_cap_ms)
    reserve_ms = math.max(reserve_ms, math.min(expert_wait_ms(), 8000))
  end

  local message
  token, model, message = ask(token, model, messages, call_functions, deadline, reserve_ms, cap, call_kind)
  local call = message.function_call
  if routed and type(call) == "table" and call.name == "consult_expert" then
    local expert = pick_expert(call)
    jarvis.log("GigaChat: сложный вопрос, зову " .. expert)
    local used
    token, used, message = ask(token, expert, expert_messages(request.messages, false), functions,
      deadline, RETRY_MIN_MS, expert_wait_ms(), call_kind)
    return finish_message(message, used, user_text, false)
  end
  return finish_message(message, model, user_text, routed and offer_enabled())
end

local function ready_status(settings)
  settings = settings or jarvis.settings or {}
  local key = settings.gigachat_auth_key or ""
  if key == "" then
    return "Укажите ключ авторизации GigaChat"
  end
  local model = settings.model
  if type(model) ~= "string" or model == "" then
    model = settings.gigachat_model
  end
  if type(model) ~= "string" or model == "" or model == "auto" then
    return "Готов, авто"
  end
  return "Готов, " .. model
end

return {
  init = function()
    math.randomseed(math.floor(jarvis.now() / 1000))
    jarvis.status(ready_status())
  end,

  configure = function(settings)
    cache.token, cache.expires_at, cache.fetched_at = nil, 0, 0
    forget_states()
    turn = { text = "", model = "" }
    pending = { active = false, question = "", answer = "" }
    jarvis.status(ready_status(settings))
  end,

  chat = chat,
}
