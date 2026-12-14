"use strict";
"require form";
"require baseclass";
"require ui";
"require tools.widgets as widgets";
"require view.podkop.main as main";

/*
 * Grouped checkbox picker for subscription nodes: nodes are grouped under
 * their subscription name; auto-select nodes exclude the regular ones.
 */
const SubscriptionNodesValue = form.Value.extend({
  __name__: "Sub.SubscriptionNodes",

  renderWidget(section_id, option_index, cfgvalue) {
    const selected = new Set(L.toArray(cfgvalue));
    const wrap = E("div", { class: "sub-nodes-picker" });
    const groups = this.subGroups || [];
    const self = this;

    if (!groups.length) {
      wrap.appendChild(
        E(
          "em",
          {},
          _("No nodes yet — add a subscription on the Subscriptions tab first"),
        ),
      );
      return wrap;
    }

    groups.forEach((sub) => {
      const group = E("div", { class: "sub-nodes-group" });

      // scrollable body so a few hundred nodes never stretch the page;
      // colors come from the bootstrap theme variables so the box follows
      // the light/dark switch (:root[data-darkmode]) instead of hardcoding
      const body = E("div", {
        class: "sub-nodes-group-body",
        style:
          "display:none;max-height:280px;overflow-y:auto;border:1px solid var(--border-color-medium);border-top:none;padding:4px 8px;background:var(--background-color-high)",
      });

      // "selected / total" badge, refreshed on every change
      const countBadge = E("span", {
        class: "sub-nodes-count",
        style: "margin:0 10px;color:var(--text-color-medium);font-weight:normal",
      });

      const updateCount = () => {
        const boxes = body.querySelectorAll("input[type=checkbox]");
        let checked = 0;
        boxes.forEach((b) => {
          if (b.checked) {
            checked++;
          }
        });
        countBadge.textContent = checked + " / " + boxes.length;
      };

      const toggle = E(
        "span",
        {
          class: "sub-nodes-toggle",
          style: "cursor:pointer;user-select:none;display:inline-block;width:1.1em;color:var(--text-color-medium)",
        },
        "▶",
      );

      const header = E(
        "div",
        {
          class: "sub-nodes-group-header",
          style:
            "display:flex;align-items:center;padding:6px 0;cursor:pointer;font-weight:bold",
        },
        [toggle, E("span", { class: "sub-nodes-group-title" }, sub.name), countBadge],
      );

      const btnSelectAll = E(
        "button",
        { type: "button", class: "cbi-button", style: "margin-left:auto;padding:1px 8px" },
        _("Select all"),
      );
      const btnDeselectAll = E(
        "button",
        { type: "button", class: "cbi-button", style: "margin-left:4px;padding:1px 8px" },
        _("Deselect all"),
      );

      btnSelectAll.addEventListener("click", (ev) => {
        ev.stopPropagation();
        const boxes = body.querySelectorAll("input[type=checkbox]");
        boxes.forEach((b) => {
          b.checked = true;
        });
        // keep the auto/regular exclusivity in sync, then refresh the badge
        if (boxes.length) {
          self.enforceAuto(section_id, boxes[0]);
        }
        updateCount();
      });

      btnDeselectAll.addEventListener("click", (ev) => {
        ev.stopPropagation();
        body.querySelectorAll("input[type=checkbox]").forEach((b) => {
          b.checked = false;
        });
        updateCount();
      });

      header.appendChild(btnSelectAll);
      header.appendChild(btnDeselectAll);

      // clicking the header (but not the buttons) collapses/expands the group
      header.addEventListener("click", () => {
        const open = body.style.display !== "none";
        body.style.display = open ? "none" : "block";
        toggle.textContent = open ? "▶" : "▼";
      });

      group.appendChild(header);
      group.appendChild(body);

      sub.nodes.forEach((n) => {
        const id = `subnode-${section_id}-${sub.sid}-${n.index}`;
        const cb = E("input", {
          type: "checkbox",
          id,
          "data-value": n.value,
          "data-sub": sub.sid,
        });
        if (n.isAuto) {
          cb.setAttribute("data-auto", "1");
        }
        if (selected.has(n.value)) {
          cb.checked = true;
        }
        cb.addEventListener("change", (ev) => {
          self.enforceAuto(section_id, ev.target);
          updateCount();
        });
        body.appendChild(
          E(
            "label",
            { class: "sub-node-item", for: id, style: "display:block;padding:2px 0" },
            [cb, " " + n.label],
          ),
        );
      });

      updateCount();

      wrap.appendChild(group);
    });

    return wrap;
  },

  formvalue(section_id) {
    const boxes = document.querySelectorAll(`input[id^="subnode-${section_id}-"]`);
    const vals = [];
    boxes.forEach((b) => {
      if (b.checked) {
        vals.push(b.getAttribute("data-value"));
      }
    });
    return vals;
  },

  enforceAuto(section_id, changed) {
    if (!changed) {
      return;
    }
    // The auto/regular exclusivity applies within one subscription only:
    // e.g. an auto node of one provider works fine together with regular
    // nodes of another provider
    const sub = changed.getAttribute("data-sub");
    const boxes = [
      ...document.querySelectorAll(
        `input[id^="subnode-${section_id}-"][data-sub="${sub}"]`,
      ),
    ];
    const checked = boxes.filter((b) => b.checked);
    const autos = checked.filter((b) => b.getAttribute("data-auto") === "1");

    if (autos.length > 0 && autos.length !== checked.length) {
      const keepAuto = changed.getAttribute("data-auto") === "1";
      boxes.forEach((b) => {
        const isAuto = b.getAttribute("data-auto") === "1";
        if (b.checked && isAuto !== keepAuto) {
          b.checked = false;
        }
      });
      ui.addNotification(
        null,
        E(
          "p",
          { class: "alert-message warning" },
          _("Auto-select nodes cannot be combined with regular nodes of the same subscription. The selection was adjusted"),
        ),
      );
    }
  },

});

function createSectionContent(section, singBoxFeatures = []) {
  let o = section.option(
    form.ListValue,
    "connection_type",
    _("Connection Type"),
    _("Select between VPN and Proxy connection methods for traffic routing"),
  );
  o.value("proxy", "Proxy");
  o.value("vpn", "VPN");
  o.value("block", "Block");
  o.value("exclusion", "Exclusion");

  o = section.option(
    form.ListValue,
    "proxy_config_type",
    _("Configuration Type"),
    _("Select how to configure the proxy"),
  );
  o.value("url", _("Connection URL"));
  o.value("selector", _("Selector"));
  o.value("urltest", _("URLTest"));
  o.value("outbound", _("Outbound Config"));
  o.value("subscription", _("Subscription"));
  o.default = "url";
  o.depends("connection_type", "proxy");

  o = section.option(
    SubscriptionNodesValue,
    "subscription_nodes",
    _("Subscription Nodes"),
    _("Select one or more nodes from the subscriptions added on the Subscriptions tab. Until nodes are selected the section routes traffic DIRECT"),
  );
  o.depends("proxy_config_type", "subscription");
  // An empty selection is allowed: the backend then routes the section
  // DIRECT (with a warning) so an unfinished section never blocks saving
  o.optional = true;
  o.load = function (section_id) {
    return main
      .executeShellCommand({
        command: "/usr/bin/podkop",
        args: ["get_subscription_info"],
        timeout: 15000,
      })
      .then((res) => {
        this.subGroups = [];
        if (res.stdout) {
          try {
            const info = JSON.parse(res.stdout);
            const seen = new Set();
            (info.subscriptions || []).forEach((sub) => {
              const nodes = [];
              (sub.nodes || []).forEach((n, i) => {
                const value = `${sub.sid}:${n.name}`;
                // duplicate profile names resolve to the same node — show once
                if (seen.has(value)) {
                  return;
                }
                seen.add(value);
                nodes.push({
                  value,
                  label: (n.is_auto ? "⚡ " : "") + n.name,
                  isAuto: n.is_auto,
                  index: i,
                });
              });
              if (nodes.length) {
                this.subGroups.push({
                  sid: sub.sid,
                  name: sub.name || sub.sid,
                  nodes,
                });
              }
            });
          } catch (_e) {}
        }
        if (section_id != null) {
          return this.map.data.get(
            "podkop",
            section_id,
            "subscription_nodes",
          );
        }
        return null;
      });
  };
  o = section.option(
    form.DynamicList,
    "extra_links",
    _("Own connections (links)"),
    _("vless://, trojan://, ss://, socks5://, hysteria2:// links — they join the same pool as subscription nodes and participate in the delay test"),
  );
  o.depends("proxy_config_type", "subscription");
  o.placeholder = "vless://...#MyName";
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }
    const links = Array.isArray(value) ? value : [value];
    for (let i = 0; i < links.length; i++) {
      const link = links[i];
      const scheme = (link.split("://")[0] || "").toLowerCase();
      if (
        ["vless", "trojan", "ss", "socks4", "socks4a", "socks5", "hysteria2", "hy2"].indexOf(scheme) === -1
      ) {
        return _("Unsupported link scheme: %s").format(scheme);
      }
      const validation = main.validateProxyUrl(link);
      if (!validation.valid) {
        return validation.message;
      }
    }
    return true;
  };

  o = section.option(
    form.TextValue,
    "proxy_string",
    _("Proxy Configuration URL"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "url");
  o.rows = 5;
  // Enable soft wrapping for multi-line proxy URLs (e.g., for URLTest proxy links)
  o.wrap = "soft";
  // Render as a textarea to allow multiple proxy URLs/configs
  o.textarea = true;
  o.rmempty = false;
  o.sectionDescriptions = new Map();
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "outbound_json",
    _("Outbound Configuration"),
    _("Enter complete outbound configuration in JSON format"),
  );
  o.depends("proxy_config_type", "outbound");
  o.rows = 10;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateOutboundJson(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "selector_proxy_links",
    _("Selector Proxy Links"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "selector");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "urltest_proxy_links",
    _("URLTest Proxy Links"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "urltest");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  if (singBoxFeatures.includes("urltest.fallbacks")) {
    o = section.option(
      form.DynamicList,
      "urltest_fallback_links",
      _("Fallback URLs"),
      _("Used in this order only while none of the URLTest proxy links responds")
    );
    o.depends("proxy_config_type", "urltest");
    o.validate = function (section_id, value) {
      // Optional
      if (!value || value.length === 0) {
        return true;
      }

      const validation = main.validateProxyUrl(value);

      if (validation.valid) {
        return true;
      }

      return validation.message;
    };
  }

  o = section.option(
    form.ListValue,
    "urltest_check_interval",
    _("URLTest Check Interval"),
    _("The interval between connectivity tests")
  );
  o.value("30s", _("Every 30 seconds"));
  o.value("1m", _("Every 1 minute"));
  o.value("3m", _("Every 3 minutes"));
  o.value("5m", _("Every 5 minutes"));
  o.default = "3m";
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");

  o = section.option(
    form.Value,
    "urltest_tolerance",
    _("URLTest Tolerance"),
    _("The maximum difference in response times (ms) allowed when comparing servers")
  );
  o.default = "50";
  o.rmempty = false;
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    const parsed = parseFloat(value);

    if (/^[0-9]+$/.test(value) && !isNaN(parsed) && isFinite(parsed) && parsed >= 50 && parsed <= 1000) {
      return true;
    }

    return _('Must be a number in the range of 50 - 1000');
  };

  o = section.option(
    form.Value,
    "urltest_testing_url",
    _("URLTest Testing URL"),
    _("The URL used to test server connectivity")
  );
  o.value("https://www.gstatic.com/generate_204", "https://www.gstatic.com/generate_204 (Google)");
  o.value("https://cp.cloudflare.com/generate_204", "https://cp.cloudflare.com/generate_204 (Cloudflare)");
  o.value("https://captive.apple.com", "https://captive.apple.com (Apple)");
  o.value("https://connectivity-check.ubuntu.com", "https://connectivity-check.ubuntu.com (Ubuntu)")
  o.default = "https://www.gstatic.com/generate_204";
  o.rmempty = false;
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");

  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  if (singBoxFeatures.includes("urltest.download_url")) {
    o = section.option(
      form.ListValue,
      "urltest_download_check",
      _("Download Check"),
      _("Before switching to a server, 64 KiB is downloaded through it, so a server that freezes connections after about 16 KB is skipped")
    );
    o.value("default", _("Default"));
    o.value("off", _("Disabled"));
    o.value("custom", _("Custom URL"));
    o.default = "default";
    o.depends("proxy_config_type", "urltest");

    o = section.option(
      form.Value,
      "urltest_download_url",
      _("Download Check URL"),
      _("The URL must serve at least 64 KiB or announce a shorter length")
    );
    Object.entries(main.URLTEST_DOWNLOAD_URL_OPTIONS).forEach(([key, label]) => {
      o.value(key, _(label));
    });
    o.default = "https://speed.cloudflare.com/__down?bytes=65536";
    o.rmempty = false;
    o.depends({ proxy_config_type: "urltest", urltest_download_check: "custom" });

    o.validate = function (section_id, value) {
      if (!value || value.length === 0) {
        return true;
      }

      const validation = main.validateUrl(value);

      if (validation.valid) {
        return true;
      }

      return validation.message;
    };
  }

  o = section.option(
    form.Flag,
    "enable_udp_over_tcp",
    _("UDP over TCP"),
    _("Applicable for SOCKS and Shadowsocks proxy"),
  );
  o.default = "0";
  o.depends("connection_type", "proxy");
  o.rmempty = false;

  o = section.option(
    widgets.DeviceSelect,
    "interface",
    _("Network Interface"),
    _("Select network interface for VPN connection"),
  );
  o.depends("connection_type", "vpn");
  o.noaliases = true;
  o.nobridges = false;
  o.noinactive = false;
  o.filter = function (section_id, value) {
    // Blocked interface names that should never be selectable
    const blockedInterfaces = [
      "br-lan",
      "eth0",
      "eth1",
      "wan",
      "phy0-ap0",
      "phy1-ap0",
      "pppoe-wan",
      "lan",
    ];

    // Reject immediately if the value matches any blocked interface
    if (blockedInterfaces.includes(value)) {
      return false;
    }

    // Try to find the device object with the given name
    const device = this.devices.find((dev) => dev.getName() === value);

    // If no device is found, allow the value
    if (!device) {
      return true;
    }

    // Get the device type (e.g., "wifi", "ethernet", etc.)
    const type = device.getType();

    // Reject wireless-related devices
    const isWireless =
      type === "wifi" || type === "wireless" || type.includes("wlan");

    return !isWireless;
  };

  o = section.option(
    form.Flag,
    "domain_resolver_enabled",
    _("Domain Resolver"),
    _("Enable built-in DNS resolver for domains handled by this section"),
  );
  o.default = "0";
  o.rmempty = false;
  o.depends("connection_type", "vpn");

  o = section.option(
    form.ListValue,
    "domain_resolver_dns_type",
    _("DNS Protocol Type"),
    _("Select the DNS protocol type for the domain resolver"),
  );
  o.value("doh", _("DNS over HTTPS (DoH)"));
  o.value("dot", _("DNS over TLS (DoT)"));
  o.value("udp", _("UDP (Unprotected DNS)"));
  o.default = "udp";
  o.rmempty = false;
  o.depends("domain_resolver_enabled", "1");

  o = section.option(
    form.Value,
    "domain_resolver_dns_server",
    _("DNS Server"),
    _("Select or enter DNS server address"),
  );
  Object.entries(main.DNS_SERVER_OPTIONS).forEach(([key, label]) => {
    o.value(key, _(label));
  });
  o.default = "8.8.8.8";
  o.rmempty = false;
  o.depends("domain_resolver_enabled", "1");
  o.validate = function (section_id, value) {
    const validation = main.validateDNS(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "community_lists",
    _("Community Lists"),
    _("Select a predefined list for routing") +
      ' <a href="https://github.com/itdoginfo/allow-domains" target="_blank">github.com/itdoginfo/allow-domains</a>',
  );
  o.placeholder = "Service list";
  Object.entries(main.DOMAIN_LIST_OPTIONS).forEach(([key, label]) => {
    o.value(key, _(label));
  });
  o.rmempty = true;
  let lastValues = [];
  let isProcessing = false;

  o.onchange = function (ev, section_id, value) {
    if (isProcessing) return;
    isProcessing = true;

    try {
      const values = Array.isArray(value) ? value : [value];
      let newValues = [...values];
      let notifications = [];

      const selectedRegionalOptions = main.REGIONAL_OPTIONS.filter((opt) =>
        newValues.includes(opt),
      );

      if (selectedRegionalOptions.length > 1) {
        const lastSelected =
          selectedRegionalOptions[selectedRegionalOptions.length - 1];
        const removedRegions = selectedRegionalOptions.slice(0, -1);
        newValues = newValues.filter(
          (v) => v === lastSelected || !main.REGIONAL_OPTIONS.includes(v),
        );
        notifications.push(
          E("p", {}, [
            E("strong", {}, _("Regional options cannot be used together")),
            E("br"),
            _(
              "Warning: %s cannot be used together with %s. Previous selections have been removed.",
            ).format(removedRegions.join(", "), lastSelected),
          ]),
        );
      }

      if (newValues.includes("russia_inside")) {
        const removedServices = newValues.filter(
          (v) => !main.ALLOWED_WITH_RUSSIA_INSIDE.includes(v),
        );
        if (removedServices.length > 0) {
          newValues = newValues.filter((v) =>
            main.ALLOWED_WITH_RUSSIA_INSIDE.includes(v),
          );
          notifications.push(
            E("p", { class: "alert-message warning" }, [
              E("strong", {}, _("Russia inside restrictions")),
              E("br"),
              _(
                "Warning: Russia inside can only be used with %s. %s already in Russia inside and have been removed from selection.",
              ).format(
                main.ALLOWED_WITH_RUSSIA_INSIDE.map(
                  (key) => main.DOMAIN_LIST_OPTIONS[key],
                )
                  .filter((label) => label !== "Russia inside")
                  .join(", "),
                removedServices.join(", "),
              ),
            ]),
          );
        }
      }

      if (JSON.stringify(newValues.sort()) !== JSON.stringify(values.sort())) {
        this.getUIElement(section_id).setValue(newValues);
      }

      notifications.forEach((notification) =>
        ui.addNotification(null, notification),
      );
      lastValues = newValues;
    } catch (e) {
      console.error("Error in onchange handler:", e);
    } finally {
      isProcessing = false;
    }
  };

  o = section.option(
    form.ListValue,
    "user_domain_list_type",
    _("User Domain List Type"),
    _("Select the list type for adding custom domains"),
  );
  o.value("disabled", _("Disabled"));
  o.value("dynamic", _("Dynamic List"));
  o.value("text", _("Text List"));
  o.default = "disabled";
  o.rmempty = false;

  o = section.option(
    form.DynamicList,
    "user_domains",
    _("User Domains"),
    _(
      "Enter domain names without protocols, e.g. example.com or sub.example.com",
    ),
  );
  o.placeholder = "Domains list";
  o.depends("user_domain_list_type", "dynamic");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateDomain(value, true);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "user_domains_text",
    _("User Domains List"),
    _(
      "Enter domain names separated by commas, spaces, or newlines. You can add comments using //",
    ),
  );
  o.placeholder =
    "example.com, sub.example.com\n// Social networks\ndomain.com test.com // personal domains";
  o.depends("user_domain_list_type", "text");
  o.rows = 8;
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const domains = main.parseValueList(value);

    if (!domains.length) {
      return _(
        "At least one valid domain must be specified. Comments-only content is not allowed.",
      );
    }

    const { valid, results } = main.bulkValidate(domains, (row) =>
      main.validateDomain(row, true),
    );

    if (!valid) {
      const errors = results
        .filter((validation) => !validation.valid) // Leave only failed validations
        .map((validation) => `${validation.value}: ${validation.message}`); // Collect validation errors

      return [_("Validation errors:"), ...errors].join("\n");
    }

    return true;
  };

  o = section.option(
    form.ListValue,
    "user_subnet_list_type",
    _("User Subnet List Type"),
    _("Select the list type for adding custom subnets"),
  );
  o.value("disabled", _("Disabled"));
  o.value("dynamic", _("Dynamic List"));
  o.value("text", _("Text List"));
  o.default = "disabled";
  o.rmempty = false;

  o = section.option(
    form.DynamicList,
    "user_subnets",
    _("User Subnets"),
    _(
      "Enter subnets in CIDR notation (e.g. 103.21.244.0/22) or single IP addresses",
    ),
  );
  o.placeholder = "IP or subnet";
  o.depends("user_subnet_list_type", "dynamic");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateSubnet(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "user_subnets_text",
    _("User Subnets List"),
    _(
      "Enter subnets in CIDR notation or single IP addresses, separated by commas, spaces, or newlines. " +
        "You can add comments using //",
    ),
  );
  o.placeholder =
    "103.21.244.0/22\n// Google DNS\n8.8.8.8\n1.1.1.1/32, 9.9.9.9 // Cloudflare and Quad9";
  o.depends("user_subnet_list_type", "text");
  o.rows = 10;
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const subnets = main.parseValueList(value);

    if (!subnets.length) {
      return _(
        "At least one valid subnet or IP must be specified. Comments-only content is not allowed.",
      );
    }

    const { valid, results } = main.bulkValidate(subnets, main.validateSubnet);

    if (!valid) {
      const errors = results
        .filter((validation) => !validation.valid) // Leave only failed validations
        .map((validation) => `${validation.value}: ${validation.message}`); // Collect validation errors

      return [_("Validation errors:"), ...errors].join("\n");
    }

    return true;
  };

  o = section.option(
    form.DynamicList,
    "local_domain_lists",
    _("Local Domain Lists"),
    _("Specify the path to the list file located on the router filesystem"),
  );
  o.placeholder = "/path/file.lst";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validatePath(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "local_subnet_lists",
    _("Local Subnet Lists"),
    _("Specify the path to the list file located on the router filesystem"),
  );
  o.placeholder = "/path/file.lst";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validatePath(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "remote_domain_lists",
    _("Remote Domain Lists"),
    _("Specify remote URLs to download and use domain lists"),
  );
  o.placeholder = "https://example.com/domains.srs";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "remote_subnet_lists",
    _("Remote Subnet Lists"),
    _("Specify remote URLs to download and use subnet lists"),
  );
  o.placeholder = "https://example.com/subnets.srs";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "fully_routed_ips",
    _("Fully Routed IPs"),
    _(
      "Specify local IP addresses or subnets whose traffic will always be routed through the configured route",
    ),
  );
  o.placeholder = "192.168.1.2 or 192.168.1.0/24";
  o.rmempty = true;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateSubnet(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.Flag,
    "mixed_proxy_enabled",
    _("Enable Mixed Proxy"),
    _(
      "Enable the mixed proxy, allowing this section to route traffic through both HTTP and SOCKS proxies",
    ),
  );
  o.default = "0";
  o.rmempty = false;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");

  o = section.option(
    form.Value,
    "mixed_proxy_port",
    _("Mixed Proxy Port"),
    _(
      "Specify the port number on which the mixed proxy will run for this section. " +
        "Make sure the selected port is not used by another service",
    ),
  );
  o.rmempty = false;
  o.depends("mixed_proxy_enabled", "1");

  o = section.option(
    form.Flag,
    "resolve_real_ip_for_routing",
    _("Resolve real IP for routing"),
    _("Enable DNS resolve to get real IP when routing"),
  );
  o.default = "0";
  o.rmempty = false;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");
}

const EntryPoint = {
  createSectionContent,
};

return baseclass.extend(EntryPoint);
