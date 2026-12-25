use serde_json::Value;
use std::sync::OnceLock;

static MESSAGES: OnceLock<Value> = OnceLock::new();

fn map() -> &'static Value {
    MESSAGES.get_or_init(|| {
        let raw = include_str!("../../resources/messages.json");
        serde_json::from_str(raw).unwrap_or(Value::Object(Default::default()))
    })
}

pub fn text(key: &str, args: &[&str]) -> String {
    let mut s = map()
        .get(key)
        .and_then(|v| v.as_str())
        .unwrap_or(key)
        .to_string();
    for (i, arg) in args.iter().enumerate() {
        s = s.replace(&format!("{{{i}}}"), arg);
    }
    s
}

pub fn t0(key: &str) -> String {
    text(key, &[])
}

pub fn reason_text(code: &str) -> String {
    let key = format!("reason.{code}");
    let v = t0(&key);
    if v == key {
        match code {
            "user_trusted" => "已按用户信任规则放行".to_string(),
            "untrusted_installer" => "安装器未声明可信的静默参数".to_string(),
            "arch_mismatch" => "安装包架构与本机不匹配".to_string(),
            "scope_machine" => "机器级安装需要管理员权限（开启管理员模式）".to_string(),
            _ => code.to_string(),
        }
    } else {
        v
    }
}
