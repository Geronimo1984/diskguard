(function () {
	"use strict";

	// Мост к Swift: window.webkit.messageHandlers.guard; в обычном браузере — демо-данные для предпросмотра.
	var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.guard;
	function send(cmd, disk) {
		if (bridge) { bridge.postMessage({ cmd: cmd, disk: disk || "" }); } else { demo(cmd, disk); }
	}
	function $(id) { return document.getElementById(id); }
	function esc(s) { return String(s == null ? "" : s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
	// Перерисовывать только то, что изменилось: лишние замены innerHTML раздували память окна.
	var drawn = {};
	function setHtml(id, html) {
		if (drawn[id] === html) return;
		drawn[id] = html;
		$(id).innerHTML = html;
	}
	function bytes(n) {
		if (!n) return "—";
		if (n >= 1e12) return (n / 1e12).toFixed(2) + " ТБ";
		if (n >= 1e9) return (n / 1e9).toFixed(1) + " ГБ";
		if (n >= 1e6) return (n / 1e6).toFixed(1) + " МБ";
		return Math.round(n / 1e3) + " КБ";
	}
	function duration(sec) {
		var m = Math.floor(sec / 60), s = sec % 60;
		return (m ? m + " МИН " : "") + s + " С";
	}

	var state = { disks: [], sleepLocked: false, busy: "", busyFor: 0, log: [], uncleanAbsent: [], settings: { idle: 0, lid: true, hotkey: true } };
	var selected = null, importantOnly = false;

	// Swift вызывает это при каждом изменении.
	window.diskguardRender = function (s) {
		state = s;
		if (!state.disks.some(function (d) { return d.device === selected; })) {
			selected = state.disks.length ? state.disks[0].device : null;
		}
		render();
	};

	function current() { return state.disks.filter(function (d) { return d.device === selected; })[0]; }
	function guardedMounted() { return state.disks.filter(function (d) { return d.mount && d.guarded; }); }

	function render() {
		renderList(); renderPosts(); renderDetail(); renderButtons(); renderSettings(); renderNfo();
	}

	function renderList() {
		var rows = state.disks.map(function (d) {
			var led = d.syscheck ? "run" : (d.unclean ? "err" : (d.mount ? "ok" : "off"));
			var flag = d.unclean ? '<span class="flag">АВАРИЯ</span>' : (!d.guarded ? '<span class="flag dim">БЕЗ ОХРАНЫ</span>' : "");
			return '<div class="item' + (d.device === selected ? " sel" : "") + '" data-dev="' + esc(d.device) + '">' +
				'<span class="led ' + led + '"></span><span class="name">' + esc(d.name) + "</span>" + flag +
				'<span class="size">' + bytes(d.size) + "</span></div>";
		});
		// Аварийно отключённые диски, которых сейчас нет, — тоже в списке.
		(state.uncleanAbsent || []).forEach(function (name) {
			rows.push('<div class="item ghost"><span class="led err"></span><span class="name">' + esc(name) +
				'</span><span class="flag">НЕТ · АВАРИЯ</span></div>');
		});
		setHtml("list", rows.length ? rows.join("") : '<div class="empty">ВНЕШНИХ ДИСКОВ НЕТ<br><br>подключите кабель</div>');
	}

	function post(id, cls, text, valCls) {
		$("lamp" + id).className = "lamp " + cls;
		$("val" + id).className = "val " + (valCls || "");
		$("val" + id).textContent = text;
	}

	function renderPosts() {
		var guarded = state.disks.filter(function (d) { return d.guarded; });
		var mounted = guarded.filter(function (d) { return d.mount; }).length;
		var checking = state.disks.some(function (d) { return d.syscheck; });
		if (state.busy || checking) { post("Sleep", "run", state.sleepLocked ? "ЗАПРЕЩЁН" : "ЖДУ...", ""); }
		else if (state.sleepLocked) { post("Sleep", "ok", "ЗАПРЕЩЁН", "good"); }
		else { post("Sleep", "", "РАЗРЕШЁН", ""); }

		if (mounted) { post("Off", "ok", "ПОД ОХРАНОЙ", "good"); }
		else { post("Off", "", "СВОБОДНО", ""); }

		if (!guarded.length) { post("Disks", "", "НЕТ", ""); }
		else if (mounted === guarded.length) { post("Disks", "ok", mounted + " / " + guarded.length + " В СЕТИ", "good"); }
		else { post("Disks", "warn", mounted + " / " + guarded.length + " В СЕТИ", "warn"); }

		var crashes = state.disks.filter(function (d) { return d.unclean; }).length + (state.uncleanAbsent || []).length;
		if (checking) { post("Crash", "run", "ПРОВЕРКА", ""); }
		else if (crashes) { post("Crash", "bad", "БЫЛА: " + crashes, "bad"); }
		else { post("Crash", "ok", "НЕ БЫЛО", "good"); }
	}

	function kv(k, v, cls) {
		return '<span class="k">' + k + '</span><span class="v ' + (cls || "") + '">' + esc(v) + "</span>";
	}

	function renderDetail() {
		var d = current();
		if (!d) {
			setHtml("detail", '<div class="empty" style="padding-top:44px">Нет внешних дисков.</div>');
			$("fillBar").style.width = "0%"; $("fillRight").textContent = "";
			$("statusText").textContent = busyLine() || "ГОТОВ К РАБОТЕ";
			return;
		}
		var stateText = d.syscheck ? "MACOS ПРОВЕРЯЕТ (" + d.syscheck + ")" : (d.mount ? "ПОДКЛЮЧЁН" : "НЕ ПОДКЛЮЧЁН");
		var html = '<div class="kv">' +
			kv("ДИСК", d.name) +
			kv("СОСТОЯНИЕ", stateText, d.syscheck ? "run" : (d.mount ? "good" : "warn")) +
			kv("УСТРОЙСТВО", "/dev/" + d.device + (d.fs ? " · " + d.fs : "")) +
			kv("ПУТЬ", d.mount || "—") +
			kv("ОХРАНА", d.guarded ? "ВКЛЮЧЕНА" : "СНЯТА — Mac может уснуть, выключение не спросит", d.guarded ? "good" : "warn") +
			(d.mount ? kv("SPOTLIGHT", d.spotlight ? "ИНДЕКСИРУЕТ — фоновая запись на диск" : "ВЫКЛЮЧЕН", d.spotlight ? "warn" : "good") : "") +
			kv("АВАРИЯ", d.unclean ? "отключился без извлечения " + d.unclean + " — нужна проверка" : "не было", d.unclean ? "bad" : "") +
			(d.zerkalo ? kv("ZERKALO", d.zerkalo, d.zerkaloClass) : "") +
			(d.smart ? kv("SMART", d.smart, d.smartClass) : "") +
			"</div>";
		setHtml("detail", html);

		var used = d.mount && d.size ? (d.size - d.free) / d.size : 0;
		$("fillBar").style.width = Math.round(used * 100) + "%";
		$("fillBar").classList.toggle("high", used > 0.9);
		$("fillRight").textContent = d.mount ? "СВОБОДНО " + bytes(d.free) + " ИЗ " + bytes(d.size) + (used > 0.9 ? " · МАЛО МЕСТА" : "") : "";
		$("statusText").textContent = busyLine() || (d.syscheck ? "MACOS ПРОВЕРЯЕТ ДИСК — НЕ ОТКЛЮЧАЙТЕ, MAC НЕ УСНЁТ"
			: d.mount ? (d.guarded ? "ДИСК ПОД ОХРАНОЙ — СОН ПО ПРОСТОЮ ЗАПРЕЩЁН" : "ДИСК ПОДКЛЮЧЁН БЕЗ ОХРАНЫ")
			: "ДИСК ВИДЕН, НО НЕ ПОДКЛЮЧЁН — НАЖМИ «ПОДКЛЮЧИТЬ»");
	}

	function busyLine() {
		return state.busy ? state.busy.toUpperCase() + (state.busyFor > 5 ? " · " + duration(state.busyFor) : "") : "";
	}

	function renderButtons() {
		var d = current(), busy = !!state.busy;
		$("mountBtn").disabled = busy || !d || !!d.mount;
		$("ejectBtn").disabled = busy || !d || !d.mount;
		$("openBtn").disabled = !d || !d.mount;
		$("verifyBtn").disabled = busy || !d || !d.mount;
		$("verifyBtn").classList.toggle("alarm", !!(d && d.unclean));
		$("mirrorBtn").disabled = busy || !d || !d.mount || !d.zerkalo;
		$("guardBtn").disabled = !d;
		$("guardBtn").textContent = "ОХРАНА: " + (d && !d.guarded ? "ВЫКЛ" : "ВКЛ");
		$("guardBtn").classList.toggle("on", !!(d && d.guarded));
		$("spotBtn").disabled = !d || !d.mount;
		$("spotBtn").textContent = "SPOTLIGHT: " + (d && d.mount && !d.spotlight ? "ВЫКЛ" : "ВКЛ");
		$("spotBtn").classList.toggle("on", !!(d && d.mount && d.spotlight));
		$("mountAllBtn").disabled = busy || !state.disks.some(function (d) { return !d.mount; });
		$("ejectAllBtn").disabled = busy || !state.disks.some(function (d) { return d.mount; });
	}

	function renderSettings() {
		var s = state.settings || {};
		$("idleBtn").textContent = "АВТО-ИЗВЛЕЧЕНИЕ: " + (s.idle ? "ПРОСТОЙ " + s.idle + " МИН" : "ВЫКЛ");
		$("idleBtn").classList.toggle("on", !!s.idle);
		$("lidBtn").textContent = "КРЫШКА: " + (s.lid ? "НАПОМИНАТЬ" : "НЕ НАПОМИНАТЬ");
		$("lidBtn").classList.toggle("on", !!s.lid);
		$("hotkeyBtn").textContent = "⌃⌥⌘E ИЗВЛЕЧЬ ВСЕ: " + (s.hotkey ? "ВКЛ" : "ВЫКЛ");
		$("hotkeyBtn").classList.toggle("on", !!s.hotkey);
		$("filterBtn").textContent = importantOnly ? "ВСЁ" : "ВАЖНОЕ";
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
		"  ║  RELEASE : DISKGUARD.v1.1-VLT       TYPE : DISK GUARD        ║",
		"  ║  GUARDS  : SLEEP · SHUTDOWN · CRASH · ZERKALO · SMART        ║",
		"  ╚══════════════════════════════════════════════════════════════╝",
		""
	]);

	var IMPORTANT = /\[(АВАРИЯ|ПРОВЕРКА|ИЗВЛ|ПОДКЛ|ZERKALO|SMART|МЕСТО|КРЫШКА|СОН)\]|ВНИМАНИЕ|не извлечён|ответ/;

	function renderNfo() {
		var lines = (state.log || []).filter(function (line) { return !importantOnly || IMPORTANT.test(line); });
		var body = lines.map(function (line) {
			var cls = /\[АВАРИЯ\]|ВНИМАНИЕ|не извлечён|НЕ скопировано|ошибк|код [1-9]/i.test(line) ? "bad"
				: /\[(ПРОВЕРКА|МЕСТО|КРЫШКА|SMART)\]/.test(line) ? "warn"
				: /извлеч|подключ|запрещён|разрешён|\[ZERKALO\]/i.test(line) ? "" : "dim";
			return cls ? '<span class="' + cls + '">' + esc(line) + "</span>" : esc(line);
		}).join("\n");
		var el = $("nfo");
		var atBottom = el.scrollTop + el.clientHeight >= el.scrollHeight - 4;
		setHtml("nfo", '<span class="hl">' + esc(NFO_HEAD.join("\n")) + "</span>\n" + body + "\n");
		if (atBottom && bridge) { el.scrollTop = el.scrollHeight; } // в демо-предпросмотре логотип остаётся видимым
	}

	// ---------- события ----------
	$("list").onclick = function (e) {
		var it = e.target.closest(".item");
		if (it && it.getAttribute("data-dev")) { selected = it.getAttribute("data-dev"); render(); }
	};
	function withDisk(cmd, field) {
		return function () { var d = current(); if (d) send(cmd, d[field]); };
	}
	$("mountBtn").onclick = withDisk("mount", "whole");
	$("ejectBtn").onclick = withDisk("eject", "whole");
	$("openBtn").onclick = function () { var d = current(); if (d && d.mount) send("open", d.mount); };
	$("verifyBtn").onclick = withDisk("verify", "device");
	$("mirrorBtn").onclick = withDisk("mirrorEject", "whole");
	$("guardBtn").onclick = withDisk("guard", "name");
	$("spotBtn").onclick = withDisk("spotlight", "mount");
	$("logBtn").onclick = function () { send("log"); };
	$("mountAllBtn").onclick = function () { send("mountAll"); };
	$("ejectAllBtn").onclick = function () { send("ejectAll"); };
	$("refreshBtn").onclick = function () { send("refresh"); };
	$("idleBtn").onclick = function () { send("idle"); };
	$("lidBtn").onclick = function () { send("lid"); };
	$("hotkeyBtn").onclick = function () { send("hotkey"); };
	$("filterBtn").onclick = function () { importantOnly = !importantOnly; render(); };

	$("scrollText").textContent =
		"*** DISKGUARD.v1.1-VLT *** ОХРАНА ВНЕШНИХ ДИСКОВ *** ПОКА ДИСК В СЕТИ — MAC НЕ УСНЁТ ПО ПРОСТОЮ *** " +
		"БЕЗ ИЗВЛЕЧЕНИЯ ДИСКА НИ ВЫКЛЮЧЕНИЯ, НИ ВЫХОДА ИЗ СЕАНСА *** КРЫШКУ НЕ ЗАКРЫВАТЬ — ЖМИ ⌃⌥⌘E И ВСЕ ДИСКИ ИЗВЛЕКУТСЯ *** " +
		"ВЫДЕРНУЛИ КАБЕЛЬ? DISKGUARD ЗАМЕТИТ И ПРЕДЛОЖИТ ПРОВЕРКУ *** ZERKALO КОПИРУЕТ? ИЗВЛЕЧЕНИЕ ПОДОЖДЁТ *** " +
		"ПЕРЕПОДКЛЮЧИТЬ КАБЕЛЬ? НЕ НАДО — ЖМИ «ПОДКЛЮЧИТЬ» *** GREETZ: ZERKALO.v1.0-GRN ***";

	setInterval(function () { send("poll"); }, 4000);
	send("ready");

	// ---------- демо для предпросмотра в браузере ----------
	function demo(cmd, arg) {
		var demoState = window.__demo || (window.__demo = {
			disks: [
				{ name: "Backup_HDD", device: "disk6s1", whole: "disk6", fs: "exFAT", mount: "/Volumes/Backup_HDD", size: 500107862016, free: 41203030016,
					guarded: true, spotlight: false, unclean: "07.12 09:41", syscheck: "", zerkalo: "зеркало 12 мин назад", zerkaloClass: "good",
					smart: "ОК · 38°C · 14210 ч · перен. 0 · ожид. 0 · ошиб. 0", smartClass: "good" },
				{ name: "Архив_USB", device: "disk7s1", whole: "disk7", fs: "", mount: "", size: 128000000000, free: 0,
					guarded: false, unclean: "", syscheck: "", zerkalo: "", zerkaloClass: "", smart: "", smartClass: "" }
			],
			uncleanAbsent: ["Старый_Диск"],
			sleepLocked: true, busy: "", busyFor: 0,
			settings: { idle: 0, lid: true, hotkey: true },
			log: [
				"07.12.2026 11:10:20  запуск v1.1",
				"07.12.2026 11:10:20  сон по простою запрещён — диски: Backup_HDD",
				"07.12.2026 11:12:02  [СОН] ВНИМАНИЕ: принудительный сон (крышка/меню) с подключённым диском: Backup_HDD",
				"07.12.2026 11:12:40  [АВАРИЯ] «Backup_HDD» отключился без извлечения (кабель, сон или сбой питания)",
				"07.12.2026 11:20:05  [ПОДКЛ] «Backup_HDD» подключён",
				"07.12.2026 11:30:00  [ZERKALO] «claude → Backup»: код 0, скопировано",
				"07.12.2026 11:31:10  [КРЫШКА] Mac на батарее, подключён «Backup_HDD» — напоминание"
			]
		});
		var d = demoState.disks.filter(function (x) { return x.device === selected; })[0];
		if (cmd === "mount" || cmd === "mountAll") { demoState.disks.forEach(function (d) { if (!d.mount) { d.mount = "/Volumes/" + d.name; d.free = 90e9; } }); }
		if (cmd === "eject" || cmd === "ejectAll") { demoState.disks.forEach(function (d) { d.mount = ""; }); }
		if (cmd === "guard" && d) { d.guarded = !d.guarded; }
		if (cmd === "spotlight") { demoState.disks.forEach(function (x) { if (x.mount === arg) { x.spotlight = !x.spotlight; } }); }
		if (cmd === "verify" && d) { d.unclean = ""; }
		if (cmd === "idle") { var st = [0, 15, 30, 60, 120]; demoState.settings.idle = st[(st.indexOf(demoState.settings.idle) + 1) % st.length]; }
		if (cmd === "lid") { demoState.settings.lid = !demoState.settings.lid; }
		if (cmd === "hotkey") { demoState.settings.hotkey = !demoState.settings.hotkey; }
		window.diskguardRender(JSON.parse(JSON.stringify(demoState)));
	}
})();
