
import json, urllib.request

lat, lon = 32.76, 118.00
url = (
    "https://api.open-meteo.com/v1/forecast"
    f"?latitude={lat}&longitude={lon}"
    "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_sum,wind_speed_10m_max"
    "&timezone=Asia%2FShanghai&forecast_days=7"
)
with urllib.request.urlopen(url, timeout=30) as resp:
    data = json.load(resp)

WMO = {
    0:"晴", 1:"大部晴朗", 2:"多云", 3:"阴",
    45:"雾", 48:"冻雾", 51:"小毛毛雨", 53:"毛毛雨", 55:"大毛毛雨",
    61:"小雨", 63:"中雨", 65:"大雨", 66:"冻雨", 67:"强冻雨",
    71:"小雪", 73:"中雪", 75:"大雪", 77:"雪粒",
    80:"阵雨", 81:"中阵雨", 82:"强阵雨", 85:"阵雪", 86:"强阵雪",
    95:"雷阵雨", 96:"雷阵雨伴冰雹", 99:"强雷阵雨伴冰雹",
}

d = data["daily"]
for i, date in enumerate(d["time"]):
    code = d["weather_code"][i]
    desc = WMO.get(code, f"天气码{code}")
    tmax = d["temperature_2m_max"][i]
    tmin = d["temperature_2m_min"][i]
    rain = d["precipitation_sum"][i]
    wind = d["wind_speed_10m_max"][i]
    print(f"{date}  {desc}  {tmin:.0f}~{tmax:.0f}C  降水{rain}mm  最大风速{wind}km/h")
print("SOURCE: Open-Meteo (no API key)")
