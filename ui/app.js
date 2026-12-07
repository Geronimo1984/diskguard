(function () {
	"use strict";

	// Мост к Swift: window.webkit.messageHandlers.guard; в обычном браузере — демо-данные для предпросмотра.
	var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.guard;
	function send(cmd, disk) {
		if (bridge) { bridge.postMessage({ cmd: cmd, disk: disk || "" }); } else { demo(cmd, disk); }
	}
	function $(id) { return document.getElementById(id); }
	function esc(s) { return String(s == null ? "" : s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
	function bytes(n) {
		if (!n) return "—";
		if (n >= 1e12) return (n / 1e12).toFixed(2) + " ТБ";
		if (n >= 1e9) return (n / 1e9).toFixed(1) + " ГБ";
		if (n >= 1e6) return (n / 1e6).toFixed(1) + " МБ";
		return Math.round(n / 1e3) + " КБ";
	}

	var state = { disks: [], sleepLocked: false, busy: "", log: [] }, selected = null;

	// Swift вызывает это при каждом изменении.
	window.diskguardRender = function (s) {
		state = s;
		if (!state.disks.some(function (d) { return d.device === selected; })) {
			selected = state.disks.length ? state.disks[0].device : null;
		}
		render();
	};

	function current() { return state.disks.filter(function (d) { return d.device === selected; })[0]; }

	function render() {
		renderList(); renderPosts(); renderDetail(); renderButtons(); renderNfo();
	}

	function renderList() {
		$("list").innerHTML = state.disks.length ? state.disks.map(function (d) {
			return '<div class="item' + (d.device === selected ? " sel" : "") + '" data-dev="' + esc(d.device) + '">' +
				'<span class="led ' + (d.mount ? "ok" : "off") + '"></span><span class="name">' + esc(d.name) + "</span>" +
				'<span class="size">' + bytes(d.size) + "</span></div>";
		}).join("") : '<div class="empty">ВНЕШНИХ ДИСКОВ НЕТ<br><br>подключите кабель</div>';
	}

	function post(id, cls, text, valCls) {
		$("lamp" + id).className = "lamp " + cls;
		$("val" + id).className = "val " + (valCls || "");
		$("val" + id).textContent = text;
	}

	function renderPosts() {
		var mounted = state.disks.filter(function (d) { return d.mount; }).length;
		if (state.busy) { post("Sleep", "run", "ЖДУ...", ""); }
		else if (state.sleepLocked) { post("Sleep", "ok", "ЗАПРЕЩЁН", "good"); }
		else { post("Sleep", "", "РАЗРЕШЁН", ""); }

		if (mounted) { post("Off", "ok", "ПОД ОХРАНОЙ", "good"); }
		else { post("Off", "", "СВОБОДНО", ""); }

		if (!state.disks.length) { post("Disks", "", "НЕТ", ""); }
		else if (mounted === state.disks.length) { post("Disks", "ok", mounted + " / " + state.disks.length + " В СЕТИ", "good"); }
		else { post("Disks", "warn", mounted + " / " + state.disks.length + " В СЕТИ", "warn"); }
	}

	function renderDetail() {
		var d = current();
		if (!d) {
			$("detail").innerHTML = '<div class="empty" style="padding-top:22px">Нет внешних дисков.</div>';
			$("fillBar").style.width = "0%"; $("fillRight").textContent = "";
			$("statusText").textContent = state.busy || "ГОТОВ К РАБОТЕ";
			return;
		}
		var stateText = d.mount ? "ПОДКЛЮЧЁН" : "НЕ ПОДКЛЮЧЁН";
		$("detail").innerHTML = '<div class="kv">' +
			'<span class="k">ДИСК</span><span class="v">' + esc(d.name) + "</span>" +
			'<span class="k">СОСТОЯНИЕ</span><span class="v ' + (d.mount ? "good" : "warn") + '">' + stateText + "</span>" +
			'<span class="k">УСТРОЙСТВО</span><span class="v">/dev/' + esc(d.device) + (d.fs ? " · " + esc(d.fs) : "") + "</span>" +
			'<span class="k">ПУТЬ</span><span class="v">' + esc(d.mount || "—") + "</span>" +
			"</div>";

		var used = d.mount && d.size ? (d.size - d.free) / d.size : 0;
		$("fillBar").style.width = Math.round(used * 100) + "%";
		$("fillBar").classList.toggle("high", used > 0.9);
		$("fillRight").textContent = d.mount ? "СВОБОДНО " + bytes(d.free) + " ИЗ " + bytes(d.size) : "";
		$("statusText").textContent = state.busy || (d.mount ? "ДИСК ПОД ОХРАНОЙ — СОН ПО ПРОСТОЮ ЗАПРЕЩЁН" : "ДИСК ВИДЕН, НО НЕ ПОДКЛЮЧЁН — НАЖМИ «ПОДКЛЮЧИТЬ»");
	}

	function renderButtons() {
		var d = current(), busy = !!state.busy;
		$("mountBtn").disabled = busy || !d || !!d.mount;
		$("ejectBtn").disabled = busy || !d || !d.mount;
		$("openBtn").disabled = !d || !d.mount;
		$("mountAllBtn").disabled = busy || !state.disks.some(function (d) { return !d.mount; });
	}

	// ---------- NFO с журналом ----------
	var FONT = {
		D: ["██████▄ ", "██    ██", "██    ██", "██    ██", "██████▀ "],
		I: ["██████", "  ██  ", "  ██  ", "  ██  ", "██████"],
		S: [" ▄█████▄", "██      ", " ▀████▄ ", "      ██", " ▀█████▀"],
		K: ["██   ▄█▀", "██ ▄█▀  ", "████▄   ", "██  ▀█▄ ", "██    ██"],
		G: [" ▄█████▄", "██      ", "██  ▄▄▄▄", "██    ██", " ▀█████▀"],
		U: ["██    ██", "██    ██", "██    ██", "██    ██", " ▀████▀ "],
		A: [" ▄████▄ ", "██    ██", "████████", "██    ██", "██    ██"],
		R: ["██████▄ ", "██    ██", "██████▀ ", "██  ▀█▄ ", "██    ██"]
	};
	var NFO_HEAD = [0, 1, 2, 3, 4].map(function (row) {
		return "  " + "DISKGUARD".split("").map(function (c) { return FONT[c][row]; }).join(" ");
	}).concat([
		"",
		"  ╔══════════════════════════════════════════════════════════════╗",
		"  ║  RELEASE : DISKGUARD.v1.0-GRN       TYPE : DISK GUARD        ║",
		"  ║  GUARDS  : SLEEP · SHUTDOWN · LOGOUT   TARGET : USB / TB     ║",
		"  ╚══════════════════════════════════════════════════════════════╝",
		""
	]);

	function renderNfo() {
		var body = (state.log || []).map(function (line) {
			var cls = /ВНИМАНИЕ|не извлечён|ошибк|код [1-9]/i.test(line) ? "bad"
				: /извлеч|подключ|запрещён|разрешён/i.test(line) ? "" : "dim";
			return cls ? '<span class="' + cls + '">' + esc(line) + "</span>" : esc(line);
		}).join("\n");
		var el = $("nfo");
		var atBottom = el.scrollTop + el.clientHeight >= el.scrollHeight - 4;
		el.innerHTML = '<span class="hl">' + esc(NFO_HEAD.join("\n")) + "</span>\n" + body + "\n";
		if (atBottom && bridge) { el.scrollTop = el.scrollHeight; } // в демо-предпросмотре логотип остаётся видимым
	}

	// ---------- события ----------
	$("list").onclick = function (e) {
		var it = e.target.closest(".item");
		if (it) { selected = it.getAttribute("data-dev"); render(); }
	};
	$("mountBtn").onclick = function () { var d = current(); if (d) send("mount", d.whole); };
	$("ejectBtn").onclick = function () { var d = current(); if (d) send("eject", d.whole); };
	$("openBtn").onclick = function () { var d = current(); if (d && d.mount) send("open", d.mount); };
	$("logBtn").onclick = function () { send("log"); };
	$("mountAllBtn").onclick = function () { send("mountAll"); };
	$("refreshBtn").onclick = function () { send("refresh"); };

	$("scrollText").textContent =
		"*** DISKGUARD.v1.0-GRN *** ОХРАНА ВНЕШНИХ ДИСКОВ *** ПОКА ДИСК В СЕТИ — MAC НЕ УСНЁТ ПО ПРОСТОЮ *** " +
		"БЕЗ ИЗВЛЕЧЕНИЯ ДИСКА НИ ВЫКЛЮЧЕНИЯ, НИ ВЫХОДА ИЗ СЕАНСА *** КРЫШКУ НЕ ЗАКРЫВАТЬ — ЕЁ DISKGUARD НЕ ОСТАНОВИТ *** " +
		"ПЕРЕПОДКЛЮЧИТЬ КАБЕЛЬ? НЕ НАДО — ЖМИ «ПОДКЛЮЧИТЬ» *** GREETZ: ZERKALO.v1.0-GRN ***";

	setInterval(function () { send("refresh"); }, 4000);
	send("refresh");

	// ---------- демо для предпросмотра в браузере ----------
	function demo(cmd) {
		var demoState = window.__demo || (window.__demo = {
			disks: [
				{ name: "Backup_HDD", device: "disk6s1", whole: "disk6", fs: "exFAT", mount: "/Volumes/Backup_HDD", size: 500107862016, free: 61203030016 },
				{ name: "Архив_USB", device: "disk7s1", whole: "disk7", fs: "APFS", mount: "", size: 128000000000, free: 0 }
			],
			sleepLocked: true, busy: "",
			log: [
				"07.12.2026 11:10:20  запуск",
				"07.12.2026 11:10:20  сон по простою запрещён — диски: Backup_HDD",
				"07.12.2026 11:10:23  запрос: выход из сеанса; внешние диски: [\"Backup_HDD\"]",
				"07.12.2026 11:10:26  отменено — выход из сеанса остановлен(о)",
				"07.12.2026 11:12:02  ВНИМАНИЕ: принудительный сон (крышка/меню) с подключённым диском: Backup_HDD"
			]
		});
		if (cmd === "mount" || cmd === "mountAll") { demoState.disks.forEach(function (d) { if (!d.mount) { d.mount = "/Volumes/" + d.name; d.free = 90e9; } }); }
		if (cmd === "eject") { demoState.disks[0].mount = ""; }
		window.diskguardRender(JSON.parse(JSON.stringify(demoState)));
	}
})();
