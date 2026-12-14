"use strict";
"require form";
"require baseclass";
"require ui";
"require rpc";
"require dom";
"require view.podkop.main as main";

/*
 * Subscriptions tab — adding runs as a wizard:
 *   step 1: friendly name → Next
 *   step 2: subscription URL → Check & continue (backend dry-run check;
 *           on error the user stays on this step and sees the reason)
 *   step 3: the created subscription form below (name and url are already
 *           filled) with interval / user-agent / hwid / Update.
 *
 * A successful check immediately stores the subscription (uci + cache) —
 * its nodes become available on the Sections tab. Nothing is applied to the
 * running service here: podkop restarts only when the user picks nodes in a
 * section and presses the system Save & Apply.
 */

const callUCICommit = rpc.declare({
	object: "uci",
	method: "commit",
	params: ["config"],
	reject: true,
});

/*
 * Ready-made public config lists (the igareck/vpn-configs-for-russia repo):
 * plain share-link files that update themselves every hour. Picking one
 * fills the URL field — GitHub raw links automatically get mirror fallback
 * (githack/jsdelivr/gitlab/codeberg) on the backend when GitHub is blocked.
 */
const IGARECK_BASE =
	"https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/refs/heads/main/";
const IGARECK_PRESETS = [
	{
		label: _("igareck • BLACK_VLESS_RUS — VLESS+xHTTP, полный"),
		file: "BLACK_VLESS_RUS.txt",
	},
	{
		label: _("igareck • BLACK_VLESS_RUS mobile — мобильный"),
		file: "BLACK_VLESS_RUS_mobile.txt",
	},
	{
		label: _("igareck • BLACK_SS+All_RUS — SS/Hy2/Vmess/Trojan"),
		file: "BLACK_SS+All_RUS.txt",
	},
	{
		label: _("igareck • Vless-Reality White-Lists Rus Mobile — обход белых списков"),
		file: "Vless-Reality-White-Lists-Rus-Mobile.txt",
	},
	{
		label: _("igareck • WHITE-CIDR-RU-all — серверы с RU-IP"),
		file: "WHITE-CIDR-RU-all.txt",
	},
	{
		label: _("igareck • WHITE-CIDR-RU-checked — RU-IP, проверенные"),
		file: "WHITE-CIDR-RU-checked.txt",
	},
];

function generateSubscriptionId(section) {
	const taken = new Set(
		(section.map.cfgsections ? section.map.cfgsections() : []).map(String),
	);

	let sid;
	do {
		sid =
			"sub_" +
			Date.now().toString(36) +
			Math.floor(Math.random() * 1679616).toString(36);
	} while (taken.has(sid));

	return sid;
}

/* The add-wizard rendered instead of the stock "name + Add" block */
function renderSubscriptionWizard(section) {
	const container = E("div", { class: "cbi-section-create-subscription" });

	const render = (children) => dom.content(container, children);

	const makeStep = (title, body) => [
		E("label", { class: "cbi-subscription-create-title" }, title),
		E("div", {}, body),
	];

	const makeHint = (text) => E("div", { class: "cbi-section-descr" }, text);

	const renderStepName = () => {
		const nameEl = E("input", {
			type: "text",
			class: "cbi-input-text",
			placeholder: _("For example: Shchuka VPN"),
		});

		const nextBtn = E(
			"button",
			{ class: "cbi-button cbi-button-add important", disabled: true },
			_("Next"),
		);
		nameEl.addEventListener("input", () => {
			nextBtn.disabled = nameEl.value.trim() === "";
		});
		nameEl.addEventListener("keyup", () => {
			nextBtn.disabled = nameEl.value.trim() === "";
		});
		nextBtn.addEventListener("click", () => {
			if (nameEl.value.trim() !== "") {
				renderStepUrl(nameEl.value.trim());
			}
		});

		render([
			...makeStep(_("Step 1 of 2 — subscription name"), nameEl),
			makeHint(
				_("Type any friendly name — your provider's or a country. A technical id is generated automatically, you never need to enter it."),
			),
		]);
		container.appendChild(nextBtn);
	};

	const renderStepUrl = (name) => {
		const urlEl = E("input", {
			type: "text",
			class: "cbi-input-text",
			placeholder: "https://example.com/sub",
		});

		const viaEl = E("select", { class: "cbi-input-select" }, [
			E("option", { value: "auto" }, _("Auto (via VPN if enabled, then direct)")),
			E("option", { value: "direct" }, _("Direct only")),
			E("option", { value: "vpn" }, _("Through VPN connections")),
		]);

		// Ready-made public lists: picking one fills the URL field
		const presetEl = E("select", { class: "cbi-input-select" }, [
			E("option", { value: "" }, _("— custom URL —")),
			...IGARECK_PRESETS.map((p) =>
				E("option", { value: IGARECK_BASE + p.file }, p.label),
			),
		]);
		presetEl.addEventListener("change", () => {
			if (presetEl.value) {
				urlEl.value = presetEl.value;
				checkBtn.disabled = false;
			}
		});

		const errEl = E("div", { class: "alert-message error", style: "display:none" });

		const checkBtn = E(
			"button",
			{ class: "cbi-button cbi-button-add important", disabled: true },
			_("Check and continue"),
		);
		const backBtn = E("button", { class: "cbi-button" }, _("Back"));

		urlEl.addEventListener("input", () => {
			checkBtn.disabled = urlEl.value.trim() === "";
		});

		backBtn.addEventListener("click", () => renderStepName());

		checkBtn.addEventListener("click", ui.createHandlerFn(section, () => {
			const url = urlEl.value.trim();
			errEl.style.display = "none";

			return main
				.executeShellCommand({
					command: "/usr/bin/podkop",
					args: ["subscription_check", url, "", "", viaEl.value],
					timeout: 120000,
				})
				.then((res) => {
					let data = null;
					try {
						data = JSON.parse(res.stdout);
					} catch (_e) {}

					if (!data || data.ok !== true) {
						const msg =
							(data && data.error) ||
							(res.stderr || "").trim() ||
							_("Cannot fetch or recognize the subscription response. Check the URL");
						errEl.textContent = msg;
						errEl.style.display = "";
						// stay on this step
						return null;
					}

					return createSubscription(
						section, name, url, viaEl.value,
					).then(() => {
						let msg = _(
							"Subscription «%s» added: %d nodes found. Now pick its nodes in a section",
						).format(name, data.count ?? 0);
						if (data.update_interval_hours) {
							msg += " " + _(
								"The list refreshes itself every %s h",
							).format(data.update_interval_hours);
						}
						ui.addNotification(null, E("p", {}, msg), "info");
					});
				})
				.catch((e) => {
					errEl.textContent = String(e.message || e);
					errEl.style.display = "";
				});
		}));

			render([
				...makeStep(
					_("Step 2 of 2 — subscription URL"),
					[
						E("div", {}, [
							E("label", {}, _("Ready-made public lists")),
							presetEl,
						]),
						urlEl,
						E("div", {}, [
							E("label", {}, _("How to check this link")),
							viaEl,
						]),
						backBtn,
						checkBtn,
					],
				),
				makeHint(
					_("Paste the link your VPN provider gave you, or pick a ready-made public list. Any http(s) link works: redirects are followed automatically, the response format is detected on the fly, and GitHub links get mirror fallback when GitHub is blocked"),
				),
				errEl,
			]);
	};

	renderStepName();
	return container;
}

/*
 * Creates the uci section, persists it (commit, no service restart) and
 * fetches the node cache so the nodes become selectable right away.
 * Unsupported connections (e.g. xhttp without podkop-engine) were already
 * filtered out by the parser — the cache only holds usable nodes.
 */
function createSubscription(section, name, url, fetchVia) {
	const sid = generateSubscriptionId(section);

	// 1. create the section (default interval)
	section.map.data.add("podkop", "subscription", sid);
	section.map.data.set("podkop", sid, "update_interval", "1h");

	// 2. stage through the form; the parse wipes empty optional fields, so
	//    fill the rendered widgets afterwards and set the values again
	return section.map
		.save(null, true)
		.then(() => {
			const nameInput = document.getElementById(
				`widget.cbid.podkop.${sid}.name`,
			);
			const urlInput = document.getElementById(
				`widget.cbid.podkop.${sid}.url`,
			);
			if (nameInput) {
				nameInput.value = name;
			}
			if (urlInput) {
				urlInput.value = url;
			}
			section.map.data.set("podkop", sid, "name", name);
			section.map.data.set("podkop", sid, "url", url);
				section.map.data.set("podkop", sid, "fetch_via", fetchVia || "auto");
			section.map.data.set("podkop", sid, "update_interval", "1h");
		})
		// 3. persist (staged rpcd changes → /etc/config), no service restart
		.then(() => callUCICommit("podkop"))
		// 4. fetch the node cache so the sections tab sees the nodes
		.then(() =>
			main.executeShellCommand({
				command: "/usr/bin/podkop",
				args: ["subscription_update", sid],
				timeout: 120000,
			}),
		);
}

function createSubscriptionsContent(section) {
	/*
	 * The wizard replaces the stock "name input + Add" block of the section
	 */
	section.renderSectionAdd = function () {
		return renderSubscriptionWizard(this);
	};

	// Stage the form and persist it; the node cache refresh follows. The
	// service restart happens on the system Save & Apply (or via the
	// built-in reload-on-change when the fetched nodes actually changed).
	const saveAndFetch = function (section_id) {
		return this.map
			.save(null, true)
			.then(() => callUCICommit("podkop"))
			.then(() =>
				main.executeShellCommand({
					command: "/usr/bin/podkop",
					args: ["subscription_update", section_id],
					timeout: 120000,
				}),
			)
			.then((res) => {
				let message = (res.stdout || res.stderr || "").trim();
				try {
					const data = JSON.parse(res.stdout);
					if (data.sid != null) {
						message = _("Subscription %s: %s (%d nodes)").format(
							data.name || data.sid,
							data.status,
							data.nodes ?? 0,
						);
					}
				} catch (_e) {}
				ui.addNotification(
					null,
					E("p", {}, message || _("Subscription saved")),
					"info",
				);
			})
			.catch((e) => {
				ui.addNotification(null, E("p", {}, String(e.message || e)), "error");
			});
	};

	let o = section.option(
		form.Value,
		"name",
		_("Name"),
		_("Display name of the subscription shown in the node lists"),
	);
	o.placeholder = _("For example: Shchuka VPN");
	o.optional = true;

	o = section.option(
		form.Value,
		"url",
		_("Subscription URL"),
		_("Paste the link your VPN provider gave you. Any http(s) link works: redirects are followed automatically and the response format is detected on the fly"),
	);
	o.optional = true;
	o.placeholder = "https://example.com/sub";
	o.validate = function (section_id, value) {
		if (!value || value.length === 0) {
			return true;
		}

		// Accept IP:port hosts too — providers often hand out bare-IP links;
		// the real check happens on "Update"/"Check" on the backend
		if (!/^https?:\/\/\S+$/i.test(value)) {
			return _("The URL must start with http:// or https://");
		}

		return true;
	};

	o = section.option(
		form.ListValue,
		"fetch_via",
		_("How to fetch this subscription"),
		_("Use if the provider blocks VPN exits or the link is only reachable directly"),
	);
	o.value("auto", _("Auto (via VPN if enabled, then direct)"));
	o.value("direct", _("Direct only"));
	o.value("vpn", _("Through VPN connections"));
	o.default = "auto";
	o.rmempty = false;

	o = section.option(
		form.ListValue,
		"update_interval",
		_("Update Interval"),
		_("How often the router fetches fresh server addresses on its own"),
	);
	o.value("30m", _("Every 30 minutes"));
	o.value("1h", _("Every hour"));
	o.value("2h", _("Every 2 hours"));
	o.value("3h", _("Every 3 hours"));
	o.value("6h", _("Every 6 hours"));
	o.value("12h", _("Every 12 hours"));
	o.value("1d", _("Every day"));
	o.default = "1h";
	o.rmempty = false;

	o = section.option(
		form.Value,
		"user_agent",
		_("User-Agent"),
		_("Leave this empty unless the provider requires a specific app. Default: %s").format(
			"MantaRay/2.36.14",
		),
	);
	o.optional = true;
	o.placeholder = "MantaRay/2.36.14";

	o = section.option(
		form.Value,
		"hwid",
		_("HWID"),
		_("Leave this empty. The device id sent as x-hwid is generated from the router MAC automatically"),
	);
	o.optional = true;

	o = section.option(
		form.Button,
		"_update",
		_("Update Subscription"),
		_("Fetch the server list right now"),
	);
	o.inputstyle = "apply";
	o.optional = true;
	o.rmempty = true;
	o.onclick = function (ev, section_id) {
		return saveAndFetch.call(this, section_id);
	};

	// What's inside this subscription: the nodes (only connections podkop
	// supports get here — unsupported ones are dropped by the parser)
	o = section.option(
		form.DummyValue,
		"_nodes",
		_("Nodes in this subscription"),
		_("These connections become available in the Sections tab (unsupported ones are filtered out automatically)"),
	);
	o.optional = true;
	o.rmempty = true;
	o.load = function () {
		return main
			.executeShellCommand({
				command: "/usr/bin/podkop",
				args: ["get_subscription_info"],
				timeout: 15000,
			})
			.then((res) => {
				this._info = null;
				if (res.stdout) {
					try {
						this._info = JSON.parse(res.stdout);
					} catch (_e) {}
				}
				return null;
			});
	};
	o.renderWidget = function (section_id) {
		const wrap = E("div", { class: "sub-nodes-list" });
		let sub = null;
		if (this._info && Array.isArray(this._info.subscriptions)) {
			sub = this._info.subscriptions.find((s) => s.sid === section_id);
		}
		if (!sub || !sub.cached) {
			wrap.appendChild(
				E(
					"em",
					{},
					_("Not fetched yet — press Update to load the server list"),
				),
			);
			return wrap;
		}
		// Collapse the node list under a spoiler: a subscription can carry
		// hundreds of entries, and an always-open <ul> stretches the page.
		// Colors come from the bootstrap theme variables so the box follows
		// the light/dark switch (:root[data-darkmode]) instead of hardcoding.
		const nodes = sub.nodes || [];
		const toggle = E(
			"span",
			{
				style: "cursor:pointer;user-select:none;display:inline-block;width:1.1em;color:var(--text-color-medium)",
			},
			"▶",
		);
		const count = E(
			"span",
			{
				style: "margin-left:8px;color:var(--text-color-medium);font-weight:normal",
			},
			String(nodes.length),
		);
		const header = E(
			"div",
			{
				style: "display:flex;align-items:center;cursor:pointer;user-select:none;font-weight:bold;padding:4px 0",
			},
			[toggle, count],
		);
		const body = E("div", {
			style: "display:none;max-height:280px;overflow-y:auto;border:1px solid var(--border-color-medium);border-top:none;padding:4px 8px;background:var(--background-color-high)",
		});
		const list = E("ul", { class: "sub-nodes-ul" });
		nodes.forEach((n) => {
			list.appendChild(
				E(
					"li",
					{},
					(n.is_auto ? "⚡ " : "") + n.name,
				),
			);
		});
		body.appendChild(list);
		header.addEventListener("click", () => {
			const open = body.style.display !== "none";
			body.style.display = open ? "none" : "block";
			toggle.textContent = open ? "▶" : "▼";
		});
		wrap.appendChild(header);
		wrap.appendChild(body);
		return wrap;
	};
	o.write = function () {};
	o.remove = function () {};
	o.textvalue = function (section_id) {
		return this.renderWidget(section_id);
	};
}

const EntryPoint = {
	createSubscriptionsContent,
};

return baseclass.extend(EntryPoint);
