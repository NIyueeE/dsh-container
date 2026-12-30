"use strict";
window.__ModuleLoader__.load({
  id: "@dsh-container/adapt",
  factory: (require) => {
    var module = { exports: {} }, exports = module.exports;
    Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });
    const React = require("react");
    const e = React.createElement;
    const NS = "containerAdapt";
    const PROJECT_URL = "https://github.com/NIyueeE/dsh-container";
    const ICON_LIGHT = typeof require.asset === "function"
      ? require.asset("plugins/@dsh-container/adapt/assets/container-adapt-icon-light.svg")
      : "";
    const ICON_DARK = typeof require.asset === "function"
      ? require.asset("plugins/@dsh-container/adapt/assets/container-adapt-icon-dark.svg")
      : "";
    const en = {
      title: "Container adaptation",
      summary: "Container-side login redirect and headless settings.",
      sectionTitle: "Runtime hooks",
      sectionHint: "Caddy handles the first login redirect, and the browser keeps the session cookie. The settings-document action is hidden because the container has no desktop.",
      loginLabel: "Login redirect",
      loginValue: "Caddy → /?token=…",
      settingsLabel: "Settings document",
      settingsValue: "Hidden (hasDocument: false)",
      source: "Built into the dsh-container image",
      project: "dsh-container on GitHub"
    };
    const zh = {
      title: "容器适配",
      summary: "容器侧的登录重定向与无桌面设置页适配。",
      sectionTitle: "运行期钩子",
      sectionHint: "Caddy 负责首次登录重定向，会话 cookie 留在浏览器。容器没有桌面，设置文档入口被隐藏。",
      loginLabel: "登录重定向",
      loginValue: "Caddy → /?token=…",
      settingsLabel: "设置文档",
      settingsValue: "已隐藏（hasDocument: false）",
      source: "随 dsh-container 镜像内置",
      project: "GitHub 上的 dsh-container"
    };
    const T = {
      labelPrimary: "var(--dsw-alias-label-primary)",
      labelSecondary: "var(--dsw-alias-label-secondary)",
      labelTertiary: "var(--dsw-alias-label-tertiary)",
      cardStroke: "var(--dsw-alias-settings-card-stroke)",
      cardFill: "var(--dsw-alias-settings-card-fill)",
      fieldFill: "var(--dsw-alias-bg-module-platform)",
      radiusMd: "var(--dsw-radius-md)",
      radiusXl: "var(--dsw-radius-xl)"
    };

    function valueField(text) {
      return e("span", {
        style: {
          display: "flex",
          alignItems: "center",
          minWidth: 0,
          height: 36,
          padding: "0 14px",
          borderRadius: T.radiusMd,
          background: T.fieldFill,
          color: T.labelPrimary,
          fontSize: 13,
          lineHeight: "20px",
          whiteSpace: "nowrap",
          overflow: "hidden",
          textOverflow: "ellipsis"
        }
      }, text);
    }

    function row(label, value) {
      return e("div", {
        style: {
          display: "grid",
          gridTemplateColumns: "minmax(0, 1fr) minmax(0, 1.55fr)",
          alignItems: "center",
          gap: 8,
          minWidth: 0,
          fontSize: 13,
          lineHeight: "20px",
          color: T.labelPrimary
        }
      },
        e("span", null, label),
        valueField(value)
      );
    }

    /**
     * The Plugins page renders its own fixed artwork for an item; replace it for
     * this item with the product mark. Scoped to this item so other plugins keep
     * their artwork. The frame stays gray; the page theme attribute swaps the
     * dark whale without changing the frame.
     */
    function pageIconCss(light, dark) {
      const hero = '[data-plugin-item-detail="dsh-container"] [class*="_identity"] > [class*="_icon"]';
      const sidebar = '[data-plugin-item="dsh-container"] [class*="_icon"]';
      return [
        `${hero},`,
        `${sidebar} {`,
        `  background-image: url("${light}");`,
        `  background-position: center;`,
        `  background-repeat: no-repeat;`,
        `}`,
        `${hero} { background-size: 36px 36px; }`,
        `${sidebar} { background-size: 22px 22px; }`,
        `${hero} > svg,`,
        `${hero} > img,`,
        `${sidebar} > svg,`,
        `${sidebar} > img { display: none; }`,
        `body[data-ds-dark-theme] ${hero},`,
        `body[data-ds-dark-theme] ${sidebar} { background-image: url("${dark}"); }`
      ].join("\n");
    }

    function installPageIcons(ctx) {
      if (typeof document === "undefined" || ICON_LIGHT === "") return;
      ctx.effect(() => {
        const style = document.createElement("style");
        style.dataset.dshContainerAdapt = "page-icons";
        style.textContent = pageIconCss(ICON_LIGHT, ICON_DARK || ICON_LIGHT);
        document.head.appendChild(style);
        return () => { style.remove(); };
      }, "dsh-container-adapt: plugin icons");
    }

    function makeCard(t) {
      return function ContainerAdaptCard({ view }) {
        if (view === "summary") return e("span", null, t("summary"));
        return e("section", {
          "aria-label": t("sectionTitle"),
          style: {
            display: "flex",
            flexDirection: "column",
            gap: 10,
            minWidth: 0,
            padding: "12px 14px",
            border: `0.5px solid ${T.cardStroke}`,
            borderRadius: T.radiusXl,
            background: T.cardFill,
            color: T.labelPrimary
          }
        },
          e("div", { style: { display: "flex", flexDirection: "column", gap: 4, minWidth: 0 } },
            e("h3", {
              style: { margin: 0, fontSize: 13, lineHeight: "20px", fontWeight: 500, color: T.labelPrimary }
            }, t("sectionTitle")),
            e("p", {
              style: { margin: 0, fontSize: 12, lineHeight: "18px", color: T.labelTertiary }
            }, t("sectionHint"))
          ),
          row(t("loginLabel"), t("loginValue")),
          row(t("settingsLabel"), t("settingsValue")),
          e("p", {
            style: { margin: 0, fontSize: 12, lineHeight: "18px", color: T.labelTertiary }
          },
            t("source"), " · ",
            e("a", {
              href: PROJECT_URL,
              target: "_blank",
              rel: "noreferrer noopener",
              style: { color: T.labelSecondary, textDecoration: "underline", textUnderlineOffset: 2 }
            }, `${t("project")} ↗`)
          )
        );
      };
    }

    const inject = ["slots", "locale"];
    function apply(ctx) {
      const t = ctx.locale.bind(NS);
      ctx.effect(() => ctx.locale.register(NS, { zh, en }), "dsh-container-adapt: dictionaries");
      installPageIcons(ctx);
      const Card = makeCard(t);
      ctx.slots.inject("plugins.item", () => ctx.slots.register({
        name: "plugins.item",
        id: "dsh-container",
        order: 50,
        label: () => t("title"),
        locale: NS
      }, Card));
    }
    exports.NS = NS;
    exports.inject = inject;
    exports.apply = apply;
    return module.exports;
  }
});
