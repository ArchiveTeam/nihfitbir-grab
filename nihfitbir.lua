local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local utf8 = require("utf8")
local html_entities = require("htmlEntities")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0
local content_type = ""

local discovered_outlinks = {}
local discovered_items = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}

local item_patterns = {
  ["^https?://fitbir%.nih%.gov/dictionary/publicData/dataElementAction!view%.action%?.-dataElementName=([^&]+)"] = "element",
  ["^https?://fitbir%.nih%.gov/dictionary/publicData/schemaMappingAction!viewSchemaMappingValues%.action%?.-dataElement=([^&]+)"] = "element",
  ["^https?://fitbir%.nih%.gov/dictionary/publicData/dataStructureAction!view%.action%?.-dataStructureName=([^&]+)"] = "form",
  ["^https?://fitbir%.nih%.gov/dictionary/publicData/dataStructureAction!lightboxView%.ajax%?.-dataStructureName=([^&]+)"] = "form",
  ["^https?://fitbir%.nih%.gov/study_profile/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile/([0-9]+)%?"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile_data/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile/image/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile/actual_forms/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile/graphs/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/study_profile/publications/([0-9]+)/?$"] = "study",
  ["^https?://fitbir%.nih%.gov/portal/ws/public/study/([0-9]+)/"] = "study",
  ["^https?://fitbir%.nih%.gov/meta_study_profile/([0-9]+)/?$"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/meta_study_profile/([0-9]+)%?"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/meta_study_profile_data/([0-9]+)/?$"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/meta_study_profile/image/([0-9]+)/?$"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/meta_study_profile/publications/([0-9]+)/?$"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/portal/ws/public/metastudy/([0-9]+)/"] = "metastudy",
  ["^https?://fitbir%.nih%.gov/submitted_data/repostudies/([0-9]+%-[0-9]+%-[0-9]+)/?$"] = "snapshot",
  ["^https?://fitbir%.nih%.gov/submitted_data/commonly_used_fs/([0-9]+%-[0-9]+%-[0-9]+)/?$"] = "snapshot",
  ["^https?://fitbir%.nih%.gov/submitted_data/totals/([0-9]+%-[0-9]+%-[0-9]+)/?$"] = "snapshot",
  ["^https?://fitbir%.nih%.gov/tbi%-core%-cde%-by%-date/([0-9]+%-[0-9]+%-[0-9]+)/?$"] = "snapshot",
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  return string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
end

find_item = function(url)
  for pattern, type_ in pairs(item_patterns) do
    local value = string.match(url, pattern)
    if value then
      return {
        ["value"]=urlparse.unescape(value),
        ["type"]=type_
      }
    end
  end
end

set_item = function(url)
  if ids[string.lower(url)] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_name = new_item_type .. ":" .. new_item_value
    if new_item_name ~= item_name then
      ids = {}
      context = {
        ["downloads"]={}
      }
      item_value = new_item_value
      item_type = new_item_type
      ids[string.lower(url)] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url)
  local lower = string.lower(url)
  if ids[lower] then
    return true
  end

  local found = find_item(url)
  if found then
    local new_item = found["type"] .. ":" .. found["value"]
    if new_item ~= item_name then
      discover_item(discovered_items, percent_encode_url(new_item))
      return false
    end
    return true
  end

  if not string.match(lower, "^https?://fitbir%.nih%.gov[/%?:]") then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
    return false
  end

  for _, allowed_url in pairs({
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementaction!geteventlogdocumentationlist.action",
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementaction!getdataelementumlsset.action",
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementaction!getsupportingdocumentationlist.action",
    "https://fitbir.nih.gov/dictionary/publicdata/schemamappingaction!getschemapvlist.action",
    "https://fitbir.nih.gov/dictionary/publicdata/datastructureaction!geteventlogdocumentationlist.action",
    "https://fitbir.nih.gov/dictionary/publicdata/datastructureaction!getformstructureumlsset.action",
    "https://fitbir.nih.gov/dictionary/publicdata/datastructureaction!getsupportingdocumentationlist.action",
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementexportaction!exportfsdataelementsdetail.action",
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementexportaction!exportfsdataelementsdetail.action?format=redcap",
    "https://fitbir.nih.gov/dictionary/publicdata/dataelementexportaction!exportfsdataelementsdetail.action?format=nlm",
  }) do
    if lower == allowed_url then
      return true
    end
  end

  for _, pattern in pairs({
    "([^/%?&;=]+)"
  }) do
    for identifier in string.gmatch(url, pattern) do
      identifier = urlparse.unescape(identifier)
      if ids[string.lower(identifier)] then
        return true
      end
    end
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  local html = nil

  downloaded[url] = true

  if abortgrab then
    return {}
  end

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, body_data)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    newurl = fix_case(newurl)
    if not string.match(newurl, "^https?://") or string.match(newurl, "[%s\\]") then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    local key = (body_data and "POST" or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_) then
      local url_data = {
        url=url_,
        headers={}
      }
      if body_data then
        url_data["body_data"] = body_data
        url_data["method"] = "POST"
        url_data["headers"]["Content-Type"]="application/x-www-form-urlencoded; charset=UTF-8"
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      if not body_data then
        addedtolist[url_] = true
        addedtolist[url] = true
      end
      return true
    end
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      check(string.gsub(newurl, ":////", "://"))
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      check(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^\\/\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%.%./") then
      if string.match(url, "^https?://[^/]+/[^/]+/") then
        check(urlparse.absolute(url, newurl))
      else
        checknewurl(string.match(newurl, "^%.%.(/.+)$"))
      end
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^vine:")
      or string.match(newurl, "^android%-app:")
      or string.match(newurl, "^ios%-app:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^irc:")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function check_item_param(newurl, body_data)
    local parameter = "dataElementName="
    if item_type == "form" then
      parameter = "dataStructureName="
    end
    parameter = parameter .. urlparse.escape(item_value)
    local identifiable_url = newurl .. "?" .. parameter
    if string.match(newurl, "%?") then
      identifiable_url = newurl .. "&" .. parameter
    end
    ids[string.lower(identifiable_url)] = true
    if context["downloads"][string.lower(newurl)] then
      context["downloads"][string.lower(identifiable_url)] = true
    end
    check(newurl, body_data)
    check(identifiable_url, body_data)
  end

  local function check_download(newurl, identifiable)
    for identifier in string.gmatch(newurl, "[%?&]fileId=([^&]+)") do
      ids[string.lower(urlparse.unescape(identifier))] = true
    end
    context["downloads"][string.lower(newurl)] = true
    if identifiable then
      check_item_param(newurl)
    else
      check(newurl)
    end
  end

  local function scan_json(value, key)
    if type(value) == "table" then
      for child_key, child in pairs(value) do
        scan_json(child, child_key)
      end
    elseif type(value) == "string" then
      if string.match(key, "^f[Ss]ShortName$") then
        check("https://fitbir.nih.gov/dictionary/publicData/dataStructureAction!view.action?dataStructureName=" .. urlparse.escape(value))
      elseif string.match(value, "^https?://") then
        check(value)
      end
    end
  end

  if allowed(url) and status_code < 300 then
    local json
    if string.match(content_type, "^application/json") then
      json = cjson.decode(read_file(file))
      if type(json) == "table" and json["success"] ~= nil then
        if json["success"] == true and type(json["data"]) == "table" then
          json = json["data"]
        elseif json["success"] == false
          and (
            string.match(url, "^https://fitbir%.nih%.gov/.-study_profile_data/" .. item_value .. "/?$")
            or string.match(url, "^https://fitbir%.nih%.gov/.-study_profile/image/" .. item_value .. "/?$")
          ) then
          return urls
        else
          error("Bad JSON from " .. url .. ".")
        end
      elseif not (
        context["downloads"][string.lower(url)]
        or string.match(url, "^https://fitbir%.nih%.gov/dictionary/publicData/.-Action!get.-%.action")
        or string.match(url, "^https://fitbir%.nih%.gov/getGrantLink")
        or (url == "https://fitbir.nih.gov/study_profile/graphs/" .. item_value and type(json) == "table")
      ) then
        error("Bad JSON from " .. url .. ".")
      end
    elseif not context["downloads"][string.lower(url)] then
      html = read_file(file)
    end
    if (
      item_type == "element"
      and string.match(url, "^https://fitbir%.nih%.gov/dictionary/publicData/dataElementAction!view%.action%?")
    ) or (
      item_type == "form"
      and string.match(url, "^https://fitbir%.nih%.gov/dictionary/publicData/dataStructureAction!view%.action%?")
    ) then
      local base = "https://fitbir.nih.gov/dictionary/publicData/"
      local event_log_data = "columns%5B0%5D%5Bparameter%5D=docNameLink&columns%5B0%5D%5Bdata%5D=docNameLink&columns%5B1%5D%5Bparameter%5D=description&columns%5B1%5D%5Bdata%5D=description&obj%5BprimaryKey%5D=docNameLink"
      local supporting_document_data = "columns%5B0%5D%5Bparameter%5D=docNameLink&columns%5B0%5D%5Bdata%5D=docNameLink&columns%5B1%5D%5Bparameter%5D=fileType.name&columns%5B1%5D%5Bdata%5D=fileType&columns%5B2%5D%5Bparameter%5D=description&columns%5B2%5D%5Bdata%5D=description&columns%5B3%5D%5Bparameter%5D=dateCreated.time&columns%5B3%5D%5Bdata%5D=dateCreated"
      if item_type == "element" then
        if string.match(url, "[?&]publicArea=true") then
          check(base .. "dataElementAction!view.action?dataElementName=" .. urlparse.escape(item_value))
        end
        check_item_param(base .. "dataElementAction!getEventLogDocumentationList.action", event_log_data)
        check_item_param(base .. "dataElementAction!getDataElementUmlsSet.action", "columns%5B0%5D%5Bparameter%5D=order&columns%5B0%5D%5Bdata%5D=order&columns%5B1%5D%5Bparameter%5D=conceptIdentifier&columns%5B1%5D%5Bdata%5D=conceptIdentifier&columns%5B2%5D%5Bparameter%5D=conceptName&columns%5B2%5D%5Bdata%5D=conceptName&columns%5B3%5D%5Bparameter%5D=terminologySrc.name&columns%5B3%5D%5Bdata%5D=terminologySrc&columns%5B4%5D%5Bparameter%5D=id&columns%5B4%5D%5Bdata%5D=id&obj%5BprimaryKey%5D=rowId")
        check_item_param(base .. "dataElementAction!getSupportingDocumentationList.action", supporting_document_data)
        check(base .. "schemaMappingAction!viewSchemaMappingValues.action?dataElement=" .. urlparse.escape(item_value))
      else
        if string.match(url, "[?&]publicArea=true") then
          check(base .. "dataStructureAction!view.action?dataStructureName=" .. urlparse.escape(item_value))
        end
        check(base .. "dataStructureAction!lightboxView.ajax?dataStructureName=" .. urlparse.escape(item_value) .. "&publicArea=true")
        check_item_param(base .. "dataStructureAction!getEventLogDocumentationList.action", event_log_data)
        check_item_param(base .. "dataStructureAction!getFormStructureUmlsSet.action", "columns%5B0%5D%5Bparameter%5D=order&columns%5B0%5D%5Bdata%5D=order&columns%5B1%5D%5Bparameter%5D=conceptIdentifier&columns%5B1%5D%5Bdata%5D=conceptIdentifier&columns%5B2%5D%5Bparameter%5D=conceptName&columns%5B2%5D%5Bdata%5D=conceptName&columns%5B3%5D%5Bparameter%5D=terminologySrc.name&columns%5B3%5D%5Bdata%5D=terminologySrc&obj%5BprimaryKey%5D=DT_RowId")
        check_item_param(base .. "dataStructureAction!getSupportingDocumentationList.action", supporting_document_data)
        check_download(base .. "dataElementExportAction!exportFSDataElementsDetail.action", true)
        check_download(base .. "dataElementExportAction!exportFSDataElementsDetail.action?format=redcap", true)
        check_download(base .. "dataElementExportAction!exportFSDataElementsDetail.action?format=nlm", true)
      end
    elseif item_type == "element"
      and string.match(url, "^https://fitbir%.nih%.gov/dictionary/publicData/schemaMappingAction!viewSchemaMappingValues%.action%?") then
      check_item_param("https://fitbir.nih.gov/dictionary/publicData/schemaMappingAction!getSchemaPvList.action", "columns%5B0%5D%5Bparameter%5D=&columns%5B0%5D%5Bdata%5D=&columns%5B1%5D%5Bparameter%5D=dataElement.name&columns%5B1%5D%5Bdata%5D=dataElementName&columns%5B2%5D%5Bparameter%5D=valueRange&columns%5B2%5D%5Bdata%5D=valueRange&columns%5B3%5D%5Bparameter%5D=valueRangeDescription&columns%5B3%5D%5Bdata%5D=valueRangeDescription&columns%5B4%5D%5Bparameter%5D=schema.name&columns%5B4%5D%5Bdata%5D=schemaName&columns%5B5%5D%5Bparameter%5D=schemaDataElementName&columns%5B5%5D%5Bdata%5D=schemaDataElementName&columns%5B6%5D%5Bparameter%5D=schemaDeId&columns%5B6%5D%5Bdata%5D=schemaDeId&columns%5B7%5D%5Bparameter%5D=permissibleValue&columns%5B7%5D%5Bdata%5D=permissibleValue&columns%5B8%5D%5Bparameter%5D=schemaPvId&columns%5B8%5D%5Bdata%5D=schemaPvId&deShortName=" .. urlparse.escape(item_value))
    elseif (item_type == "element" or item_type == "form")
      and string.match(url, "Action!getSupportingDocumentationList%.action") then
      for _, document in ipairs(json["data"]) do
        check_download(urlparse.absolute(url, cjson.decode(document["docNameLink"])["url"]))
      end
    elseif (item_type == "element" or item_type == "form")
      and string.match(url, "^https://fitbir%.nih%.gov/dictionary/publicData/.-Action!get.-%.action")
      and type(json["data"]) ~= "table" then
      error("Bad dictionary data.")
    elseif item_type == "study" or item_type == "metastudy" then
      local profile = string.gsub(item_type, "metastudy", "meta_study") .. "_profile"
      if url == "https://fitbir.nih.gov/" .. profile .. "/" .. item_value
        or url == "https://fitbir.nih.gov/" .. profile .. "/" .. item_value .. "/" then
        check("https://fitbir.nih.gov/" .. profile .. "_data/" .. item_value)
      elseif url == "https://fitbir.nih.gov/" .. profile .. "_data/" .. item_value then
        if tostring(json["id"]) ~= item_value then
          error("Inconsistent profile data.")
        end
        check("https://fitbir.nih.gov/" .. profile .. "/image/" .. item_value)
        if item_type == "study" then
          check("https://fitbir.nih.gov/study_profile/actual_forms/" .. item_value)
          check("https://fitbir.nih.gov/study_profile/graphs/" .. item_value)
          for _, grant in ipairs(json["grantSet"]) do
            ids[string.lower(grant["grantId"])] = true
            check("https://fitbir.nih.gov/getGrantLinkNIHReporter/" .. grant["grantId"])
            check("https://fitbir.nih.gov/getGrantLinkUSASpending/" .. grant["grantId"])
          end
        end
        check("https://fitbir.nih.gov/" .. profile .. "/publications/" .. item_value)
      elseif url == "https://fitbir.nih.gov/" .. profile .. "/image/" .. item_value then
        check(json["profileImage"])
      elseif item_type == "study"
        and url == "https://fitbir.nih.gov/study_profile/actual_forms/" .. item_value then
        scan_json(json)
      elseif url == "https://fitbir.nih.gov/" .. profile .. "/publications/" .. item_value then
        if json["publications"] ~= cjson.null then
          for _, data in ipairs(json["publications"]) do
            local publication = data
            if item_type == "metastudy" then
              publication = data["publication"]
            end
            if publication["userFileId"] and publication["userFileId"] ~= "" then
              check_download("https://fitbir.nih.gov/portal/ws/public/" .. item_type .. "/" .. item_value .. "/publication/" .. publication["id"] .. "/download")
            end
          end
        end
        scan_json(json)
      elseif string.match(url, "^https://fitbir%.nih%.gov/getGrantLink") then
        if type(json) == "string" and json ~= "" then
          check(json)
        elseif json ~= "" and json ~= cjson.null then
          error("Bad grant link data.")
        end
      end
    elseif item_type == "snapshot" then
      if string.match(url, "^https://fitbir%.nih%.gov/submitted_data/repostudies/") then
        check("https://fitbir.nih.gov/submitted_data/commonly_used_fs/" .. item_value)
        check("https://fitbir.nih.gov/submitted_data/totals/" .. item_value)
        if item_value >= "2021-02-28" then
          check("https://fitbir.nih.gov/tbi-core-cde-by-date/" .. item_value)
        end
      elseif string.match(url, "/tbi%-core%-cde%-by%-date/") then
        for _, element in ipairs(json["cdesummary"]) do
          check("https://fitbir.nih.gov/dictionary/publicData/dataElementAction!view.action?dataElementName=" .. urlparse.escape(element["deName"]))
        end
      end
      scan_json(json)
    end

    if html then
      for newurl in string.gmatch(string.gsub(html, "&[qQ][uU][oO][tT];", '"'), '([^"]+)') do
        checknewurl(newurl)
      end
      for newurl in string.gmatch(string.gsub(html, "&#039;", "'"), "([^']+)") do
        checknewurl(newurl)
      end
      for newurl in string.gmatch(html, "[^%-]href='([^']+)'") do
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, '[^%-]href="([^"]+)"') do
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, "[^%-]src='([^']+)'") do
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, '[^%-]src="([^"]+)"') do
        checknewshorturl(newurl)
      end
      for newurl in string.gmatch(html, ":%s*url%(([^%)]+)%)") do
        checknewurl(string.gsub(newurl, "^[\"'](.-)[\"']$", "%1"))
      end
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"]["headers"]
  status_code = http_stat["statcode"]
  content_type = headers["content-type"] and string.lower(headers["content-type"][1]) or ""
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if status_code == 429
    or status_code >= 500
    or (
      status_code ~= 200
      and status_code ~= 206
      and not (status_code >= 300 and status_code <= 399)
    ) then
    retry_url = true
    return false
  end
  if http_stat["len"] == 0
    and (
      status_code == 200
      or status_code == 206
    ) then
    retry_url = true
    return false
  end
  if status_code == 200 and context["downloads"][string.lower(url["url"])] then
    local disposition = headers["content-disposition"]
    if not disposition or not string.match(string.lower(disposition[1]), "attachment") then
      retry_url = true
      return false
    end
  end
  if abortgrab then
    print("Not writing to WARC.")
    return false
  end
  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  set_item(url["url"])
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 then
    if http_stat["newloc"] then
      newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    end
    if newloc and context["downloads"][string.lower(url["url"])] then
      context["downloads"][string.lower(newloc)] = true
    end
    if newloc
      and not string.match(string.lower(newloc), "^https?://fitbir%.nih%.gov/") then
      allowed(newloc)
      tries = 0
      return wget.actions.EXIT
    end
    if not newloc or (not processed(newloc) and not allowed(newloc)) then
      retry_url = true
    end
  end

  if status_code == 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.random(
      math.floor(math.pow(2, tries-0.5)),
      math.floor(math.pow(2, tries))
    )
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  if newloc and processed(newloc) then
    tries = 0
    return wget.actions.EXIT
  end

  tries = 0

  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()
  for key, data in pairs({
    ["nihfitbir-2rf12wjig8mmcav4"] = discovered_items,
    ["urls-sgm9vw5ljn181bc1"] = discovered_outlinks
  }) do
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
