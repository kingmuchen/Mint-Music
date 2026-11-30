/// v3 插件可用的 Lodash 兼容层。
///
/// CeruMusic v3 SDK 的 `ctx.utils.lodash` 提供 Lodash 的纯函数集合，官方示例
/// 插件即通过 `ctx.utils.lodash.trim()` 等调用。Flutter 宿主不打包 Lodash，
/// 这里提供覆盖常用 API 的等价实现；未覆盖的方法返回 `undefined` 而不抛错，
/// 让插件可以自行降级。
class V3Lodash {
  static const String source = r'''
(function () {
  var hasOwn = function (o, k) {
    return o != null && Object.prototype.hasOwnProperty.call(o, k);
  };
  var isArr = Array.isArray;
  var isObj = function (v) {
    var t = typeof v;
    return v !== null && (t === 'object' || t === 'function');
  };
  var isPlain = function (v) {
    if (!isObj(v) || !hasOwn(v, 'constructor')) return false;
    var c = v.constructor;
    if (typeof c !== 'function') return false;
    return Function.prototype.toString.call(c) === Function.prototype.toString.call(Object);
  };
  var isStr = function (v) { return typeof v === 'string' || v instanceof String; };
  var isNum = function (v) { return typeof v === 'number' || v instanceof Number; };
  var keys = Object.keys;
  var slice = function (a, start) {
    return Array.prototype.slice.call(a, start || 0);
  };
  var values = function (o) {
    if (o == null) return [];
    if (isArr(o)) return o.slice();
    return keys(Object(o)).map(function (k) { return o[k]; });
  };
  var toStr = function (v) {
    if (v == null) return '';
    if (isArr(v)) return v.map(function (x) { return toStr(x); }).join(',');
    return String(v);
  };
  var cloneDeep = function (v) {
    if (!isObj(v)) return v;
    if (isArr(v)) return v.map(cloneDeep);
    if (isPlain(v)) {
      var out = {};
      keys(v).forEach(function (k) { out[k] = cloneDeep(v[k]); });
      return out;
    }
    return v;
  };
  var isEqual = function (a, b) {
    if (a === b) return true;
    if (a == null || b == null) return a === b;
    if (typeof a !== 'object' || typeof b !== 'object') return a !== a && b !== b;
    if (isArr(a) !== isArr(b)) return false;
    if (isArr(a)) {
      if (a.length !== b.length) return false;
      for (var i = 0; i < a.length; i++) if (!isEqual(a[i], b[i])) return false;
      return true;
    }
    if (!isPlain(a) || !isPlain(b)) return false;
    var ka = keys(a), kb = keys(b);
    if (ka.length !== kb.length) return false;
    for (var j = 0; j < ka.length; j++) {
      if (!hasOwn(b, ka[j]) || !isEqual(a[ka[j]], b[ka[j]])) return false;
    }
    return true;
  };
  var toPath = function (path) {
    if (isArr(path)) return path.map(String);
    return String(path).replace(/\[(\d+)\]/g, '.$1').split('.').filter(function (p) { return p !== ''; });
  };
  var baseGet = function (obj, path, def) {
    if (obj == null) return def;
    var parts = toPath(path);
    var cur = obj;
    for (var i = 0; i < parts.length; i++) {
      if (cur == null) return def;
      cur = cur[parts[i]];
    }
    return cur === undefined ? def : cur;
  };
  var baseSet = function (obj, path, value) {
    if (obj == null || obj !== Object(obj)) return obj;
    var parts = toPath(path);
    if (!parts.length) return obj;
    var cur = obj;
    for (var i = 0; i < parts.length - 1; i++) {
      var key = parts[i];
      if (!isObj(cur[key])) cur[key] = /^\d+$/.test(parts[i + 1]) ? [] : {};
      cur = cur[key];
    }
    cur[parts[parts.length - 1]] = value;
    return obj;
  };
  var identity = function (v) { return v; };
  var iteratee = function (fn) {
    if (typeof fn === 'function') return fn;
    if (fn == null) return identity;
    if (isStr(fn)) return function (v) { return v == null ? undefined : v[fn]; };
    if (isArr(fn)) return function (v) {
      if (v == null) return undefined;
      for (var i = 0; i < fn.length; i += 2) if (v[fn[i]] !== fn[i + 1]) return false;
      return true;
    };
    if (isPlain(fn)) return function (v) {
      if (v == null) return false;
      for (var k in fn) { if (!hasOwn(fn, k)) continue; if (v[k] !== fn[k]) return false; }
      return true;
    };
    return identity;
  };
  var sortBy = function (collection, fn) {
    var arr = values(collection);
    var it = iteratee(fn);
    return arr
      .map(function (v, i) { return { v: v, i: i, k: it(v, i, arr) }; })
      .sort(function (a, b) {
        if (a.k < b.k) return -1;
        if (a.k > b.k) return 1;
        return a.i - b.i;
      })
      .map(function (x) { return x.v; });
  };
  var words = function (s) {
    return String(s == null ? '' : s)
      .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
      .replace(/[^a-zA-Z0-9\u4e00-\u9fa5]+/g, ' ')
      .trim()
      .split(/\s+/)
      .filter(function (w) { return w !== ''; });
  };
  var lower = function (s) { return String(s == null ? '' : s).toLowerCase(); };
  var upper = function (s) { return String(s == null ? '' : s).toUpperCase(); };
  var capitalize = function (s) {
    var t = lower(s);
    return t.charAt(0).toUpperCase() + t.slice(1);
  };

  var _ = {
    isArray: isArr,
    isObject: isObj,
    isPlainObject: isPlain,
    isString: isStr,
    isNumber: isNum,
    isBoolean: function (v) { return v === true || v === false; },
    isFunction: function (v) { return typeof v === 'function'; },
    isNil: function (v) { return v == null; },
    isNull: function (v) { return v === null; },
    isUndefined: function (v) { return v === undefined; },
    isEmpty: function (v) {
      if (v == null) return true;
      if (isArr(v) || isStr(v)) return v.length === 0;
      if (isPlain(v)) return keys(v).length === 0;
      return true;
    },
    isEqual: isEqual,
    isFinite: function (v) { return typeof v === 'number' && isFinite(v); },

    keys: function (o) { return o == null ? [] : keys(Object(o)); },
    values: values,
    entries: function (o) {
      var k = keys(Object(o));
      return k.map(function (key) { return [key, o[key]]; });
    },
    pick: function (o) {
      var out = {};
      var args = slice(arguments, 1);
      var flat = [];
      args.forEach(function (p) {
        flat = flat.concat(isArr(p) ? p : keys(Object(p)).filter(function (k) { return p[k]; }));
      });
      flat.forEach(function (k) { if (hasOwn(o, k)) out[k] = o[k]; });
      return out;
    },
    omit: function (o) {
      var out = {};
      var args = slice(arguments, 1);
      var flat = [];
      args.forEach(function (p) {
        flat = flat.concat(isArr(p) ? p : keys(Object(p)).filter(function (k) { return p[k]; }));
      });
      keys(Object(o)).forEach(function (k) { if (flat.indexOf(k) < 0) out[k] = o[k]; });
      return out;
    },
    get: baseGet,
    set: baseSet,
    has: function (o, path) { return baseGet(o, path, undefined) !== undefined; },
    merge: function () {
      var out = {};
      slice(arguments).forEach(function (s) {
        if (!isObj(s)) return;
        keys(Object(s)).forEach(function (k) {
          var v = s[k];
          if (isPlain(v) && isPlain(out[k])) out[k] = _.merge(out[k], v);
          else out[k] = cloneDeep(v);
        });
      });
      return out;
    },
    defaults: function () {
      var out = {};
      slice(arguments).forEach(function (s) {
        if (!isObj(s)) return;
        keys(Object(s)).forEach(function (k) { if (out[k] === undefined) out[k] = cloneDeep(s[k]); });
      });
      return out;
    },
    clone: function (v) {
      if (!isObj(v)) return v;
      if (isArr(v)) return v.slice();
      if (isPlain(v)) { var o = {}; keys(v).forEach(function (k) { o[k] = v[k]; }); return o; }
      return v;
    },
    cloneDeep: cloneDeep,
    mapValues: function (o, fn) {
      var out = {};
      var it = iteratee(fn);
      keys(Object(o)).forEach(function (k) { out[k] = it(o[k], k, o); });
      return out;
    },
    omitBy: function (o, fn) {
      var out = {};
      var it = iteratee(fn);
      keys(Object(o)).forEach(function (k) { if (!it(o[k], k, o)) out[k] = o[k]; });
      return out;
    },
    pickBy: function (o, fn) {
      var out = {};
      var it = iteratee(fn);
      keys(Object(o)).forEach(function (k) { if (it(o[k], k, o)) out[k] = o[k]; });
      return out;
    },
    invert: function (o) {
      var out = {};
      keys(Object(o)).forEach(function (k) { out[o[k]] = k; });
      return out;
    },
    fromPairs: function (list) {
      var out = {};
      (list || []).forEach(function (p) { out[p[0]] = p[1]; });
      return out;
    },
    toPairs: function (o) { return _.entries(o); },

    first: function (a) { return a == null ? undefined : values(a)[0]; },
    last: function (a) { return a == null ? undefined : values(a).slice(-1)[0]; },
    head: function (a) { return _.first(a); },
    tail: function (a) { return values(a).slice(1); },
    take: function (a, n) { return values(a).slice(0, n < 0 ? 0 : n); },
    drop: function (a, n) { return values(a).slice(n < 0 ? 0 : n); },
    takeRight: function (a, n) { return n <= 0 ? [] : values(a).slice(-n); },
    dropRight: function (a, n) { return n <= 0 ? values(a).slice() : values(a).slice(0, -n); },
    chunk: function (a, size) {
      var out = [];
      var arr = values(a);
      var step = size > 0 ? size : 1;
      for (var i = 0; i < arr.length; i += step) out.push(arr.slice(i, i + step));
      return out;
    },
    compact: function (a) { return values(a).filter(function (v) { return !!v; }); },
    uniq: function (a) {
      var seen = [];
      return values(a).filter(function (v) {
        if (seen.indexOf(v) >= 0) return false;
        seen.push(v);
        return true;
      });
    },
    uniqBy: function (a, fn) {
      var it = iteratee(fn);
      var seen = [];
      return values(a).filter(function (v) {
        var k = it(v);
        for (var i = 0; i < seen.length; i++) if (isEqual(seen[i], k)) return false;
        seen.push(k);
        return true;
      });
    },
    flatten: function (a) {
      var out = [];
      values(a).forEach(function (v) { if (isArr(v)) out = out.concat(v); else out.push(v); });
      return out;
    },
    flattenDeep: function (a) {
      var out = [];
      var walk = function (list) {
        list.forEach(function (v) { if (isArr(v)) walk(v); else out.push(v); });
      };
      walk(values(a));
      return out;
    },
    difference: function (a) {
      var other = [];
      slice(arguments, 1).forEach(function (r) { other = other.concat(values(r)); });
      return values(a).filter(function (v) { return other.indexOf(v) < 0; });
    },
    intersection: function (a) {
      var other = [];
      slice(arguments, 1).forEach(function (r) { other = other.concat(values(r)); });
      return values(a).filter(function (v) { return other.indexOf(v) >= 0; });
    },
    union: function () {
      var out = [];
      slice(arguments).forEach(function (l) {
        values(l).forEach(function (v) { if (out.indexOf(v) < 0) out.push(v); });
      });
      return out;
    },
    zip: function () {
      var arrs = slice(arguments).map(values);
      var len = arrs.reduce(function (m, a) { return Math.max(m, a.length); }, 0);
      var out = [];
      for (var i = 0; i < len; i++) out.push(arrs.map(function (a) { return a[i]; }));
      return out;
    },
    unzip: function (a) {
      var rows = values(a);
      var len = rows.reduce(function (m, r) { return Math.max(m, values(r).length); }, 0);
      var out = [];
      for (var i = 0; i < len; i++) out.push(rows.map(function (r) { return values(r)[i]; }));
      return out;
    },
    indexOf: function (a, v) { return values(a).indexOf(v); },
    lastIndexOf: function (a, v) {
      var arr = values(a);
      for (var i = arr.length - 1; i >= 0; i--) if (arr[i] === v) return i;
      return -1;
    },
    includes: function (a, v) {
      if (isStr(a)) return a.indexOf(v) >= 0;
      return values(a).indexOf(v) >= 0;
    },
    range: function (start, end, step) {
      if (end === undefined) { end = start; start = 0; }
      step = step || 1;
      var out = [];
      if (step > 0) for (var i = start; i < end; i += step) out.push(i);
      else for (var j = start; j > end; j += step) out.push(j);
      return out;
    },
    sample: function (a) {
      var arr = values(a);
      return arr.length ? arr[Math.floor(Math.random() * arr.length)] : undefined;
    },
    sampleSize: function (a, n) {
      var arr = values(a).slice();
      var out = [];
      while (out.length < n && arr.length) out.push(arr.splice(Math.floor(Math.random() * arr.length), 1)[0]);
      return out;
    },
    shuffle: function (a) {
      var arr = values(a).slice();
      for (var i = arr.length - 1; i > 0; i--) {
        var j = Math.floor(Math.random() * (i + 1));
        var t = arr[i]; arr[i] = arr[j]; arr[j] = t;
      }
      return arr;
    },
    reverse: function (a) { return values(a).slice().reverse(); },
    sortBy: sortBy,
    orderBy: function (a, fns, orders) {
      var its = (isArr(fns) ? fns : [fns]).map(iteratee);
      var dirs = isArr(orders) ? orders : [orders];
      return values(a).slice().sort(function (x, y) {
        for (var i = 0; i < its.length; i++) {
          var kx = its[i](x), ky = its[i](y);
          if (kx < ky) return (dirs[i] === 'desc') ? 1 : -1;
          if (kx > ky) return (dirs[i] === 'desc') ? -1 : 1;
        }
        return 0;
      });
    },
    groupBy: function (a, fn) {
      var it = iteratee(fn);
      var out = {};
      values(a).forEach(function (v) {
        var k = String(it(v));
        (out[k] || (out[k] = [])).push(v);
      });
      return out;
    },
    keyBy: function (a, fn) {
      var it = iteratee(fn);
      var out = {};
      values(a).forEach(function (v) { out[it(v)] = v; });
      return out;
    },
    countBy: function (a, fn) {
      var it = iteratee(fn);
      var out = {};
      values(a).forEach(function (v) {
        var k = String(it(v));
        out[k] = (out[k] || 0) + 1;
      });
      return out;
    },
    partition: function (a, fn) {
      var it = iteratee(fn);
      var yes = [], no = [];
      values(a).forEach(function (v) { (it(v) ? yes : no).push(v); });
      return [yes, no];
    },
    every: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      return arr.every(function (v, i) { return it(v, i, arr); });
    },
    some: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      return arr.some(function (v, i) { return it(v, i, arr); });
    },
    find: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      for (var i = 0; i < arr.length; i++) if (it(arr[i], i, arr)) return arr[i];
      return undefined;
    },
    findIndex: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      for (var i = 0; i < arr.length; i++) if (it(arr[i], i, arr)) return i;
      return -1;
    },
    filter: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      return arr.filter(function (v, i) { return it(v, i, arr); });
    },
    map: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      return arr.map(function (v, i) { return it(v, i, arr); });
    },
    forEach: function (a, fn) {
      var it = iteratee(fn);
      var arr = values(a);
      arr.forEach(function (v, i) { it(v, i, arr); });
      return arr;
    },
    reduce: function (a, fn, acc) {
      var it = iteratee(fn);
      var arr = values(a);
      var i = 0;
      if (acc === undefined) { acc = arr[0]; i = 1; }
      for (; i < arr.length; i++) acc = it(acc, arr[i], i, arr);
      return acc;
    },
    times: function (n, fn) {
      var out = [];
      for (var i = 0; i < n; i++) out.push(fn(i));
      return out;
    },
    size: function (a) {
      if (a == null) return 0;
      if (isArr(a) || isStr(a)) return a.length;
      if (isPlain(a)) return keys(a).length;
      return 0;
    },
    castArray: function (v) {
      if (v == null) return [];
      return isArr(v) ? v : [v];
    },
    toArray: function (v) { return _.castArray(v).slice(); },
    at: function (a, n) {
      var arr = values(a);
      return arr[n < 0 ? arr.length + n : n];
    },

    trim: function (s) { return s == null ? '' : String(s).trim(); },
    trimStart: function (s) { return s == null ? '' : String(s).replace(/^\s+/, ''); },
    trimEnd: function (s) { return s == null ? '' : String(s).replace(/\s+$/, ''); },
    capitalize: capitalize,
    lowerCase: lower,
    upperCase: upper,
    upperFirst: function (s) { var t = String(s == null ? '' : s); return t.charAt(0).toUpperCase() + t.slice(1); },
    lowerFirst: function (s) { var t = String(s == null ? '' : s); return t.charAt(0).toLowerCase() + t.slice(1); },
    camelCase: function (s) {
      return words(s).map(function (w, i) {
        var t = lower(w);
        return i === 0 ? t : t.charAt(0).toUpperCase() + t.slice(1);
      }).join('');
    },
    kebabCase: function (s) { return words(s).map(lower).join('-'); },
    snakeCase: function (s) { return words(s).map(lower).join('_'); },
    startCase: function (s) { return words(s).map(capitalize).join(' '); },
    padStart: function (s, len, ch) {
      var t = String(s == null ? '' : s);
      ch = ch === undefined ? ' ' : String(ch);
      while (t.length < len) t = ch + t;
      return t;
    },
    padEnd: function (s, len, ch) {
      var t = String(s == null ? '' : s);
      ch = ch === undefined ? ' ' : String(ch);
      while (t.length < len) t = t + ch;
      return t;
    },
    repeat: function (s, n) { return n > 0 ? String(s == null ? '' : s).repeat(n) : ''; },
    startsWith: function (s, t, pos) { return String(s == null ? '' : s).indexOf(t, pos || 0) === (pos || 0); },
    endsWith: function (s, t, pos) {
      var str = String(s == null ? '' : s);
      var end = pos === undefined ? str.length : pos;
      return str.slice(0, end).slice(-String(t).length) === String(t);
    },
    escape: function (s) {
      return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
        return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
      });
    },
    unescape: function (s) {
      return String(s == null ? '' : s).replace(/&amp;|&lt;|&gt;|&quot;|&#39;/g, function (c) {
        return { '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'" }[c];
      });
    },

    identity: identity,
    noop: function () {},
    negate: function (fn) { return function () { return !fn.apply(this, arguments); }; },
    once: function (fn) {
      var called = false, result;
      return function () {
        if (!called) { called = true; result = fn.apply(this, arguments); }
        return result;
      };
    },
    memoize: function (fn, resolver) {
      var cache = {};
      var key = resolver || function (a) { return a; };
      return function () {
        var k = key.apply(this, arguments);
        if (!hasOwn(cache, k)) cache[k] = fn.apply(this, arguments);
        return cache[k];
      };
    },
    debounce: function (fn, wait) {
      var timer = null;
      return function () {
        var self = this, args = arguments;
        if (timer) clearTimeout(timer);
        timer = setTimeout(function () { timer = null; fn.apply(self, args); }, wait || 0);
      };
    },
    throttle: function (fn, wait) {
      var last = 0, timer = null;
      return function () {
        var self = this, args = arguments, now = Date.now();
        if (now - last >= (wait || 0)) {
          last = now;
          fn.apply(self, args);
        } else if (!timer) {
          timer = setTimeout(function () {
            timer = null;
            last = Date.now();
            fn.apply(self, args);
          }, (wait || 0) - (now - last));
        }
      };
    },

    sum: function (a) {
      return values(a).reduce(function (acc, v) { return acc + (isNum(v) ? v : 0); }, 0);
    },
    mean: function (a) {
      var arr = values(a).filter(isNum);
      return arr.length ? _.sum(arr) / arr.length : 0;
    },
    max: function (a) {
      return values(a).reduce(function (m, v) { return v > m ? v : m; }, -Infinity);
    },
    min: function (a) {
      return values(a).reduce(function (m, v) { return v < m ? v : m; }, Infinity);
    },
    round: function (v, p) {
      var f = Math.pow(10, p || 0);
      return Math.round(v * f) / f;
    },
    ceil: function (v) { return Math.ceil(v); },
    floor: function (v) { return Math.floor(v); },
    clamp: function (v, lo, hi) { return Math.min(Math.max(v, lo), hi); },
    random: function (lo, hi) {
      if (hi === undefined) { hi = lo; lo = 0; }
      return lo + Math.random() * (hi - lo);
    },
    toNumber: function (v) {
      var n = parseFloat(v);
      return isNaN(n) ? 0 : n;
    },
    toString: toStr
  };

  globalThis.__mintLodash = _;
  return _;
})()
''';
}
