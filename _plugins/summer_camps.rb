# frozen_string_literal: true

require "date"

module EastsideCalendar
  # /summer-camps/ is a day-camp directory, not an event hub.
  # Sign-up status is computed at build from America/Los_Angeles today.
  module SummerCamps
    AGES = [
      ["preschool", "Preschool 3-5"],
      ["kids", "Kids 6-10"],
      ["tweens", "Tweens 11-13"],
      ["teens", "Teens 14+"]
    ].freeze
    TYPES = [
      ["parks", "Parks"],
      ["sports", "Sports"],
      ["stem", "STEM"],
      ["arts", "Arts"],
      ["outdoor", "Nature/outdoor"],
      ["general", "General day camp"]
    ].freeze
    EXTRAS = {
      "newcastle" => "Newcastle",
      "preston" => "Preston"
    }.freeze
    EXTRA_COORDS = {
      "newcastle" => [47.5390, -122.1557],
      "preston" => [47.5262, -121.9367]
    }.freeze
    BANNED = %w[parentmap.com seattleschild.com macaronikid.com].freeze

    module_function

    # The coming summer. After August, camps are posting next year's dates.
    def season_year(today)
      today.month >= 9 ? today.year + 1 : today.year
    end

    def prepare(site)
      today = EventCalendar.pacific_today(site.time)
      year = season_year(today)
      names = city_names(site.data["cities"])
      coords = city_coords(site.data["cities"])
      sanitize_sponsors(site, names, coords, today, year)
      rows = Array(site.data["summer_camps"]).select { |row| row.is_a?(Hash) }
      camps = []
      rows.each do |row|
        camp = build(row, names, coords, today, year, site)
        camps << camp if camp
      end
      directory = camps.select { |camp| camp["in_directory"] }
      reconciled = reconcile_sponsors(site, directory, names, coords)
      directory = reconciled["directory"]
      listings = reconciled["listings"]
      towns = group_towns(directory, listings, names)
      confirmed = camps.count { |camp| camp["confirmed_#{year}"] }
      town_index = {}
      towns.each_with_index do |town, index|
        town_index[town["id"]] = index
        town["camps"].each { |camp| camp["town_order"] = index }
      end
      listings.each do |listing|
        listing["town_order"] = town_index[listing["town"]] || listing["town_order"]
      end
      Jekyll.logger.info("Summer camps:", "#{directory.size + listings.size} in the directory, #{confirmed} with #{year} info")
      {
        "camps" => camps,
        "towns" => towns,
        "total" => directory.size + listings.size,
        "confirmed" => confirmed,
        "types" => TYPES.map { |id, label| { "id" => id, "label" => label } },
        "ages" => AGES.map { |id, label| { "id" => id, "label" => label } }
      }
    end

    def city_coords(cities)
      coords = EXTRA_COORDS.dup
      Array(cities).each do |city|
        next unless city.is_a?(Hash)

        id = squash(city["id"])
        lat = city["lat"]
        lon = city["lon"] || city["lng"]
        coords[id] = [lat.to_f, lon.to_f] if !id.empty? && lat.is_a?(Numeric) && lon.is_a?(Numeric)
      end
      coords
    end

    def normalize_url(url)
      url.to_s.strip.downcase.sub(%r{\Ahttps?://(?:www\.)?}, "").sub(%r{/+\z}, "")
    end

    # Link paid listings to existing free rows so a camp never appears twice,
    # inherit full filter/group metadata, and cap at 1 sponsored listing per city.
    def reconcile_sponsors(site, directory, names, coords)
      raw = site.data["sponsors"]
      return { "directory" => directory, "listings" => [] } unless raw.is_a?(Hash)

      listings = Array(raw["listings"])
      return { "directory" => directory, "listings" => [] } if listings.empty?

      by_id = {}
      by_url = {}
      directory.each do |camp|
        by_id[camp["id"]] = camp
        by_url[normalize_url(camp["source"])] = camp
      end

      kept = []
      replaced_ids = {}
      per_town = Hash.new(0)

      listings.each do |listing|
        match = nil
        match = by_id[listing["camp_id"]] if !listing["camp_id"].to_s.empty?
        match ||= by_id[listing["id"]]
        match ||= by_url[normalize_url(listing["url"])]

        town = match ? match["town_id"] : listing["town"]
        if per_town[town] >= 1
          Jekyll.logger.warn("Sponsors:", "skipping extra sponsored listing #{listing["name"]} in #{town} (max 1 per city)")
          next
        end
        per_town[town] += 1

        if match
          replaced_ids[match["id"]] = true
          listing["dom_id"] = match["id"]
          listing["replaces_camp_id"] = match["id"]
          listing["town"] = match["town_id"]
          listing["town_name"] = match["town_name"]
          unless listing["has_own_type"]
            listing["type"] = match["type"]
            listing["type_label"] = match["type_label"]
            listing["type_order"] = match["type_order"].to_s
          end
          listing["ages"] = match["age_groups"] if Array(listing["ages"]).empty?
          listing["full_day"] = match["full_day"] if listing["full_day"].nil?
          if listing["lat"].nil? || listing["lng"].nil?
            listing["lat"] = match["lat"]
            listing["lng"] = match["lng"]
            listing["approx_coords"] = match["approx_coords"]
          end
          if listing["has_own_signup"] != true
            listing["signup"] = match["signup_group"]
            listing["signup_label"] = match["signup_label"]
            listing["signup_order"] = match["signup_order"]
            listing["signup_sort"] = match["signup_sort"]
            listing["signup_text"] = match["signup"]
            listing["reg_status"] = match["reg_status"]
          end
          listing["meta"] = match["meta"] if listing["meta"].to_s.empty?
          listing["blurb"] = match["blurb"] if listing["blurb"].to_s.empty?
          listing["search_text"] = [listing["search_text"], match["search_text"]].reject(&:empty?).join(" ")
        else
          listing["dom_id"] = "sponsor-#{listing["id"]}"
          if (listing["lat"].nil? || listing["lng"].nil?) && coords[town]
            listing["lat"] = coords[town][0]
            listing["lng"] = coords[town][1]
            listing["approx_coords"] = true
          end
        end

        kept << listing
      end

      raw["listings"] = kept
      remaining = directory.reject { |camp| replaced_ids[camp["id"]] }
      { "directory" => remaining, "listings" => kept }
    end

    def group_towns(camps, listings, names)
      order = names.keys + EXTRAS.keys
      groups = camps.group_by { |camp| camp["town_id"] }
      sponsor_groups = listings.group_by { |listing| listing["town"] }
      order.filter_map do |town|
        rows = groups[town] || []
        ads = sponsor_groups[town] || []
        next if rows.empty? && ads.empty?

        rows = rows.sort_by { |camp| camp["group_sort"] }
        town_name = rows.first ? rows.first["town_name"] : ads.first["town_name"]
        {
          "id" => town,
          "name" => town_name,
          "count" => rows.size,
          "total_count" => rows.size + ads.size,
          "camps" => rows
        }
      end
    end

    def reg_status_for(bucket)
      return "open" if bucket["id"] == "open"
      return "dated" if bucket["id"] == "dated" || bucket["id"].to_s.start_with?("date-")

      "tba"
    end

    def build_search_text(*parts)
      parts.map { |part| squash(part).downcase }.reject(&:empty?).uniq.join(" ")
    end

    def build(row, names, coords, today, year, site)
      raw_name = squash(row["name"])
      id = squash(row["id"])
      town = squash(row["town"])
      source = row["source"].to_s.strip
      if raw_name.empty? || id.empty? || town.empty?
        Jekyll.logger.error("Summer camps:", "incomplete row #{raw_name}")
        return nil
      end
      unless source.match?(%r{\Ahttps://\S+\z})
        Jekyll.logger.error("Summer camps:", "no https source for #{raw_name}")
        return nil
      end
      host = source.sub(%r{\Ahttps://(?:www\.)?}i, "").split("/").first.to_s.downcase
      if BANNED.any? { |banned| host.end_with?(banned) }
        Jekyll.logger.error("Summer camps:", "banned source for #{raw_name}")
        return nil
      end
      town_name = names[town] || EXTRAS[town] || squash(row["town_name"])
      if town_name.empty?
        Jekyll.logger.error("Summer camps:", "unknown town #{town} for #{raw_name}")
        return nil
      end
      name = raw_name.sub(/\s*\(#{Regexp.escape(town_name)}\)\z/i, "")
      ages = Array(row["age_groups"]).map { |value| value.to_s.strip }.reject(&:empty?)
      unknown = ages.reject { |key| AGES.any? { |pair| pair[0] == key } }
      unless unknown.empty?
        Jekyll.logger.error("Summer camps:", "bad ages #{unknown.join(", ")} on #{name}")
        return nil
      end
      type = squash(row["type"])
      type_label = TYPES.assoc(type)&.last
      if type_label.nil?
        Jekyll.logger.error("Summer camps:", "bad type #{type} on #{name}")
        return nil
      end
      text = [name, row["blurb"], row["hint"], row["signup"], row["weeks"], row["price"], row["location"]].join(" ")
      if text.include?("—")
        Jekyll.logger.error("Summer camps:", "em dash in #{name}")
        return nil
      end

      status = status_for(row, today)
      bucket = signup_bucket(row, today, year)
      featured = row["featured"] == true
      photo = featured ? photo_for(row["photo"], name, site) : nil
      return nil if featured && photo.nil?

      has_exact = row["lat"].is_a?(Numeric) && row["lng"].is_a?(Numeric)
      fallback = coords[town]
      lat = has_exact ? row["lat"] : (fallback ? fallback[0] : nil)
      lng = has_exact ? row["lng"] : (fallback ? fallback[1] : nil)
      approx_coords = !has_exact && !lat.nil? && !lng.nil?

      reg_sort = signup_sort(row, today)
      meta_short = join_bits(known_age(row), short_day(row))

      camp = {
        "id" => id,
        "lat" => lat,
        "lng" => lng,
        "approx_coords" => approx_coords,
        "name" => name,
        "name_sort" => name.downcase,
        "town_id" => town,
        "town" => town_name,
        "town_name" => town_name,
        "city_id" => names.key?(town) ? town : "",
        "type" => type,
        "type_label" => type_label,
        "type_order" => TYPES.index { |pair| pair[0] == type } || 9,
        "age_groups" => ages,
        "full_day" => row["full_day"] == true,
        "meta" => skim_meta(row, town_name),
        "meta_short" => meta_short,
        "signup" => skim_signup(row, today, year),
        "source" => source,
        "source_label" => presence(row["source_label"], "Camp site"),
        "featured" => featured,
        "feature_rank" => row["feature_rank"].to_i,
        "in_directory" => row["in_directory"] != false,
        "on_signup_list" => row["on_signup_list"] == true,
        "confirmed_#{year}" => row["confirmed_#{year}"] == true,
        "signup_sort" => reg_sort,
        "group_sort" => "#{reg_sort}-#{name.downcase}",
        "signup_group" => bucket["id"],
        "signup_label" => bucket["label"],
        "signup_order" => bucket["order"],
        "reg_status" => reg_status_for(bucket),
        "search_text" => build_search_text(type_label, row["location"], row["blurb"], row["hint"], row["weeks"]),
        "audiences" => audiences(row, today),
        "blurb" => squash(row["blurb"]),
        "card_when" => card_when(row, status, year)
      }
      if photo
        camp["image"] = photo["image"]
        camp["image_alt"] = photo["alt"]
        camp["image_credit"] = photo["credit"]
        camp["image_source"] = photo["source"]
        camp["href"] = source
        camp["external"] = true
        camp["title"] = name
        camp["when"] = camp["card_when"]
        camp["place"] = squash(row["card_place"])
        camp["city"] = town_name
        camp["place_city"] = town_name
      end
      camp
    end

    def photo_for(photo, name, site)
      return missing_photo(name) unless photo.is_a?(Hash)

      image = photo["image"].to_s.strip
      alt = squash(photo["alt"])
      credit = squash(photo["credit"])
      source = photo["source"].to_s.strip
      if image.empty? || alt.empty? || credit.empty? || !source.match?(%r{\Ahttps://\S+\z})
        return missing_photo(name)
      end
      if alt.include?("—") || credit.include?("—")
        Jekyll.logger.error("Summer camps:", "em dash in the photo for #{name}")
        return nil
      end
      path = File.join(site.source, image.sub(%r{\A/}, ""))
      unless File.file?(path)
        Jekyll.logger.error("Summer camps:", "missing photo file for #{name}")
        return nil
      end
      { "image" => image, "alt" => alt, "credit" => credit, "source" => source }
    end

    def missing_photo(name)
      Jekyll.logger.error("Summer camps:", "no usable photo for #{name}")
      nil
    end

    def date_status(date, open_flag, today = nil)
      return "Open now" if open_flag && date.nil?
      return "Not posted yet" unless date.is_a?(Date)

      day = today || Date.today
      days = (date - day).to_i
      return "Open now" if days <= 0
      return "Opens in 1 day" if days == 1

      "Opens in #{days} days"
    end

    def status_for(row, today)
      return "Open now" if row["signup_open"] == true

      date_status(camp_date(row["reg_on"]), false, today)
    end

    def audiences(row, today)
      lines = Array(row["audiences"]).select { |line| line.is_a?(Hash) }
      return [] if lines.empty?

      lines.map do |line|
        {
          "who" => squash(line["who"]),
          "status" => date_status(camp_date(line["reg_on"]), line["open"] == true, today),
          "hint" => squash(line["hint"])
        }
      end
    end

    # Three short facts. Ages are omitted when the page did not list them.
    # Day length is Full day or Half or full day. The town is always there.
    def skim_meta(row, town_name)
      join_bits(known_age(row), short_day(row), town_name)
    end

    def known_age(row)
      label = squash(row["age_label"])
      return nil if label.empty?
      return nil if label.match?(/\Aages (on the|vary)\b/i)

      label
    end

    def short_day(row)
      label = squash(row["day_label"]).downcase
      half = label.include?("half")
      full = row["full_day"] == true || label.include?("full day")
      return "Half or full day" if half && full
      return "Full day" if full

      nil
    end

    def abbr_date(date)
      "#{Date::ABBR_MONTHNAMES[date.month]} #{date.day}"
    end

    def abbr_month_name(name)
      idx = Date::MONTHNAMES.index { |m| m && m.casecmp?(name) }
      idx ? Date::ABBR_MONTHNAMES[idx] : name[0, 3]
    end

    # Open now, Sign-up opens Jan 19, resident/general split, or confirmed/not-posted note.
    def skim_signup(row, today, year)
      return "Open now" if row["signup_open"] == true

      auds = Array(row["audiences"]).select { |line| line.is_a?(Hash) }
      dated_auds = auds.filter_map do |line|
        d = camp_date(line["reg_on"])
        d ? { who: squash(line["who"]), date: d } : nil
      end
      if dated_auds.size >= 2
        res = dated_auds.find { |a| a[:who].match?(/resident/i) } || dated_auds.first
        gen = dated_auds.find { |a| a != res } || dated_auds.last
        if res[:date] != gen[:date]
          if res[:date] <= today && gen[:date] > today
            return "Residents open now, general #{abbr_date(gen[:date])}"
          elsif res[:date] <= today && gen[:date] <= today
            return "Open now"
          elsif res[:date] > today && gen[:date] > today
            return "Residents #{abbr_date(res[:date])}, general #{abbr_date(gen[:date])}"
          end
        end
      end

      dates = [camp_date(row["reg_on"])]
      auds.each { |line| dates << camp_date(line["reg_on"]) }
      dates.compact!
      return "Open now" if dates.any? { |date| date <= today }

      future = dates.select { |date| date > today }.min
      return "Sign-up opens #{abbr_date(future)}" if future

      if row["confirmed_#{year}"] == true
        return confirmed_tba_text(row, year)
      end

      hint = past_signup_phrase(row, year - 1)
      hint ? "#{year} dates not posted yet · #{hint}" : "#{year} dates not posted yet"
    end

    def confirmed_tba_text(row, year)
      hint = squash(row["hint"])
      if (m = hint.match(/early\s+(January|February|March|April|May|June)\b/i))
        return "Opens early #{abbr_month_name(m[1])} #{year}"
      end
      if hint.match?(/brochure/i)
        return "#{year} brochure posted, registration TBA"
      end
      if hint.match?(/waitlist/i)
        return "#{year} dates TBA (waitlist open)"
      end
      if (m = hint.match(/check back in\s+(January|February|March|April|May)\b/i))
        return "#{year} info posted (check in #{abbr_month_name(m[1])})"
      end
      "#{year} info posted, registration TBA"
    end

    def past_signup_phrase(row, _fallback_year)
      hint = squash(row["hint"])
      return nil unless hint.match?(/regist/i)

      match = hint.match(/registered(?:\s+on)?\s+(January|February|March|April|May|June|July|August|September|October|November|December)\s+(\d{1,2})\b/i)
      return nil unless match

      day = match[2].to_i
      span = day <= 10 ? "early" : day <= 20 ? "mid-" : "late"
      gap = span.end_with?("-") ? "" : " "
      "Last year: #{span}#{gap}#{match[1]}"
    end

    def card_when(row, status, year)
      custom = squash(row["card_when"])
      return custom.gsub("{{status}}", status) unless custom.empty?
      return "Open now" if row["signup_open"] == true
      return status if camp_date(row["reg_on"])

      "#{year} dates not posted yet"
    end

    # Three clean buckets: Open now, {year} date set, Not posted yet.
    def signup_bucket(row, today, year = nil)
      year ||= season_year(today)
      if row["signup_open"] == true
        return { "id" => "open", "label" => "Open now", "order" => "0" }
      end

      dates = [camp_date(row["reg_on"])]
      Array(row["audiences"]).each do |line|
        dates << camp_date(line["reg_on"]) if line.is_a?(Hash)
      end
      dates.compact!
      return { "id" => "later", "label" => "Not posted yet", "order" => "2" } if dates.empty?
      return { "id" => "open", "label" => "Open now", "order" => "0" } if dates.any? { |date| date <= today }

      {
        "id" => "dated",
        "label" => "#{year} date set",
        "order" => "1"
      }
    end

    def signup_sort(row, today)
      if row["signup_open"] == true
        return "0-#{squash(row["name"]).downcase}"
      end
      dates = [camp_date(row["reg_on"])]
      dates.concat(Array(row["audiences"]).map { |line| line.is_a?(Hash) ? camp_date(line["reg_on"]) : nil })
      dates.compact!
      future = dates.select { |date| date > today }.min
      return "1-#{future.iso8601}" if future

      past = dates.select { |date| date <= today }.max
      return "0-#{past.iso8601}" if past

      ref = camp_date(row["ref_sort"]) || Date.new(2099, 12, 31)
      "2-#{ref.iso8601}"
    end

    def camp_date(value)
      Date.iso8601(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def sanitize_sponsors(site, names, coords, today, year)
      raw = site.data["sponsors"]
      return unless raw.is_a?(Hash)

      seasons = raw["seasons"].is_a?(Hash) ? raw["seasons"] : {}
      seasons.each do |key, season|
        next unless season.is_a?(Hash)

        clean_sponsor_line(season, "season #{key}", site)
        season["cards"] = Array(season["cards"]).filter_map { |card| clean_sponsor_card(card, "season #{key}") }
      end
      raw["seasons"] = seasons

      cards = raw["cards"].is_a?(Hash) ? raw["cards"] : {}
      cards["weekend"] = Array(cards["weekend"]).filter_map { |card| clean_sponsor_card(card, "weekend card") }
      cities = cards["cities"].is_a?(Hash) ? cards["cities"] : {}
      cities.each do |city, list|
        cities[city] = Array(list).filter_map { |card| clean_sponsor_card(card, "#{city} card") }
      end
      cards["cities"] = cities
      raw["cards"] = cards

      raw["listings"] = Array(raw["listings"]).filter_map { |row| clean_listing(row, names, coords, site, today, year) }

      email = raw["email"].is_a?(Hash) ? raw["email"] : {}
      clean_sponsor_line(email, "email", site)
      if email["line"].to_s.include?("—")
        Jekyll.logger.error("Sponsors:", "em dash in the email line")
        email["line"] = ""
      else
        email["line"] = squash(email["line"])
      end
      raw["email"] = email
    end

    def clean_sponsor_line(row, label, site = nil)
      name = squash(row["name"])
      url = row["url"].to_s.strip
      if name.include?("—")
        Jekyll.logger.error("Sponsors:", "em dash in #{label}")
        row["name"] = ""
        return
      end
      if name.empty?
        row["name"] = ""
        return
      end
      unless url.match?(%r{\Ahttps://\S+\z})
        Jekyll.logger.error("Sponsors:", "no https url for #{label}")
        row["name"] = ""
        return
      end
      row["name"] = name
      row["url"] = url
      if row["blurb"]
        blurb = squash(row["blurb"])
        row["blurb"] = blurb.include?("—") ? "" : blurb
      end
      if row["logo"] && site
        logo = squash(row["logo"])
        path = File.join(site.source, logo.sub(%r{\A/}, ""))
        row["logo"] = (!logo.empty? && File.file?(path)) ? logo : ""
        logo_alt = squash(row["logo_alt"])
        row["logo_alt"] = logo_alt.include?("—") ? "" : logo_alt
      end
    end

    def clean_sponsor_card(card, label)
      return nil unless card.is_a?(Hash)

      title = squash(card["title"])
      href = card["href"].to_s.strip
      text = [title, card["blurb"], card["when"], card["place"], card["town"], card["alt"], card["credit"]].join(" ")
      if title.empty? || text.include?("—")
        Jekyll.logger.error("Sponsors:", "bad card for #{label}")
        return nil
      end
      unless href.match?(%r{\Ahttps://\S+\z})
        Jekyll.logger.error("Sponsors:", "no https link for #{label}")
        return nil
      end
      card["title"] = title
      card["href"] = href
      card["sponsored"] = true
      card["external"] = true
      card["town"] = "Sponsored" if squash(card["town"]).empty?
      card
    end

    def clean_listing(row, names, coords, site, today, year)
      return nil unless row.is_a?(Hash)

      name = squash(row["name"])
      url = row["url"].to_s.strip
      town = squash(row["town"])
      text = [name, row["blurb"], row["meta"], row["alt"], row["credit"], row["signup"]].join(" ")
      if name.empty? || text.include?("—")
        Jekyll.logger.error("Sponsors:", "bad camp listing #{name}")
        return nil
      end
      unless url.match?(%r{\Ahttps://\S+\z})
        Jekyll.logger.error("Sponsors:", "no https url for #{name}")
        return nil
      end
      town_name = names[town] || EXTRAS[town]
      if town_name.nil? || town_name.empty?
        Jekyll.logger.error("Sponsors:", "unknown town #{town} for #{name}")
        return nil
      end

      raw_type = squash(row["type"])
      has_own_type = !raw_type.empty?
      type = has_own_type ? raw_type : "general"
      found = TYPES.each_with_index.find { |pair, _index| pair[0] == type }
      if found.nil?
        Jekyll.logger.error("Sponsors:", "bad type #{type} on #{name}")
        return nil
      end
      type_label = found[0][1]
      type_order = found[1].to_s

      ages = Array(row["ages"]).map { |value| value.to_s.strip }.reject(&:empty?)
      unknown = ages.reject { |key| AGES.any? { |pair| pair[0] == key } }
      unless unknown.empty?
        Jekyll.logger.error("Sponsors:", "bad ages on #{name}")
        return nil
      end

      photo = listing_photo(row, name, site)
      return nil if photo.nil?

      has_own_signup = row["signup_open"] == true || !squash(row["reg_on"]).empty?
      bucket = signup_bucket(row, today, year)
      signup_text = squash(row["signup"])
      signup_text = skim_signup(row, today, year) if signup_text.empty? && has_own_signup

      has_exact = row["lat"].is_a?(Numeric) && row["lng"].is_a?(Numeric)
      fallback = coords[town]
      lat = has_exact ? row["lat"] : (fallback ? fallback[0] : nil)
      lng = has_exact ? row["lng"] : (fallback ? fallback[1] : nil)

      id = squash(row["id"])
      id = name.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "") if id.empty?
      order = (names.keys + EXTRAS.keys).index(town) || 0
      {
        "id" => id,
        "dom_id" => "sponsor-#{id}",
        "camp_id" => squash(row["camp_id"]),
        "name" => name,
        "name_sort" => name.downcase,
        "url" => url,
        "town" => town,
        "town_name" => town_name,
        "town_order" => order,
        "has_own_type" => has_own_type,
        "type" => type,
        "type_label" => type_label,
        "type_order" => type_order,
        "ages" => ages,
        "full_day" => row.key?("full_day") ? (row["full_day"] == true) : nil,
        "lat" => lat,
        "lng" => lng,
        "approx_coords" => !has_exact && !lat.nil? && !lng.nil?,
        "has_own_signup" => has_own_signup,
        "signup" => bucket["id"],
        "signup_label" => bucket["label"],
        "signup_order" => bucket["order"],
        "signup_sort" => signup_sort(row, today),
        "signup_text" => signup_text,
        "reg_status" => reg_status_for(bucket),
        "group_sort" => "0-#{name.downcase}",
        "meta" => squash(row["meta"]),
        "blurb" => squash(row["blurb"]),
        "search_text" => build_search_text(type_label, row["meta"], row["blurb"], town_name)
      }.merge(photo)
    end

    # A missing image is fine. A broken image drops the whole listing.
    def listing_photo(row, name, site)
      image = squash(row["image"])
      return {} if image.empty?

      alt = squash(row["alt"])
      credit = squash(row["credit"])
      source = row["image_source"].to_s.strip
      path = File.join(site.source, image.sub(%r{\A/}, ""))
      if alt.empty? || credit.empty? || alt.include?("—") || credit.include?("—") ||
         !source.match?(%r{\Ahttps://\S+\z}) || !File.file?(path)
        Jekyll.logger.error("Sponsors:", "bad photo for #{name}")
        return nil
      end

      { "image" => image, "alt" => alt, "credit" => credit, "image_source" => source }
    end

    def city_names(cities)
      TextUtil.city_names(cities)
    end

    def join_bits(*parts)
      parts.map { |part| squash(part) }.reject(&:empty?).join(" · ")
    end

    def squash(value)
      TextUtil.squash(value)
    end

    def presence(value, fallback)
      text = squash(value)
      text.empty? ? fallback : text
    end
  end

  class SummerCampsGenerator < Jekyll::Generator
    priority :low

    def generate(site)
      page_data = SummerCamps.prepare(site)
      site.data["summer_camps_page"] = page_data
      year = SummerCamps.season_year(EventCalendar.pacific_today(site.time))
      site.pages.each do |page|
        sample = page.data["sample_camp"]
        sample["signup"] = "#{year} dates not posted yet" if sample.is_a?(Hash)
      end
      places = page_data["camps"].select { |camp| camp["in_directory"] }.map do |camp|
        { "name" => camp["name"], "href" => camp["source"] }
      end
      site.pages.each do |page|
        next unless page.data["camps"]

        page.data["places"] = places
      end
    end
  end
end
