// Easing curves of t from 0 to 1, the same formulas as Satin's Swift easing functions
// (Animation/Easings.swift), so a curve's name means one curve on the CPU and the GPU.
// Each is `ease` and the Swift `Easing` case's name: easeLinear, easeInOutSine, ...

#ifndef SATIN_EASING_METAL
#define SATIN_EASING_METAL

float easeLinear(float t) {
    return t;
}

float easeSmoothstep(float t) {
    return t * t * (3.0 - 2.0 * t);
}

float easeSmootherstep(float t) {
    return t * t * t * (t * (6.0 * t - 15.0) + 10.0);
}

float easeInSine(float t) {
    return sin(1.5707963 * t);
}

float easeOutSine(float t) {
    return 1.0 + sin(1.5707963 * (t - 1.0));
}

float easeInOutSine(float t) {
    return 0.5 * (1.0 + sin(3.1415926 * (t - 0.5)));
}

float easeInQuad(float t) {
    return t * t;
}

float easeOutQuad(float t) {
    return t * (2.0 - t);
}

float easeInOutQuad(float t) {
    return t < 0.5 ? 2.0 * t * t : t * (4.0 - 2.0 * t) - 1.0;
}

float easeInCubic(float t) {
    return t * t * t;
}

float easeOutCubic(float t) {
    const float u = t - 1.0;
    return 1.0 + u * u * u;
}

float easeInOutCubic(float t) {
    return t < 0.5 ? 4.0 * t * t * t : 1.0 - pow(-2.0 * t + 2.0, 3.0) / 2.0;
}

float easeInQuart(float t) {
    const float t2 = t * t;
    return t2 * t2;
}

float easeOutQuart(float t) {
    const float u = t - 1.0;
    const float u2 = u * u;
    return 1.0 - u2 * u2;
}

float easeInOutQuart(float t) {
    if (t < 0.5) {
        const float t2 = t * t;
        return 8.0 * t2 * t2;
    }
    const float u = t - 1.0;
    const float u2 = u * u;
    return 1.0 - 8.0 * u2 * u2;
}

float easeInQuint(float t) {
    const float t2 = t * t;
    return t * t2 * t2;
}

float easeOutQuint(float t) {
    const float u = t - 1.0;
    const float u2 = u * u;
    return 1.0 + u * u2 * u2;
}

float easeInOutQuint(float t) {
    return t < 0.5 ? 16.0 * t * t * t * t * t : 1.0 - pow(-2.0 * t + 2.0, 5.0) / 2.0;
}

float easeInExpo(float t) {
    return (pow(2.0, 8.0 * t) - 1.0) / 255.0;
}

float easeOutExpo(float t) {
    return 1.0 - pow(2.0, -8.0 * t);
}

float easeInOutExpo(float t) {
    return t < 0.5 ? (pow(2.0, 16.0 * t) - 1.0) / 510.0 : 1.0 - 0.5 * pow(2.0, -16.0 * (t - 0.5));
}

float easeInCirc(float t) {
    return 1.0 - sqrt(1.0 - t);
}

float easeOutCirc(float t) {
    return sqrt(t);
}

float easeInOutCirc(float t) {
    return t < 0.5 ? (1.0 - sqrt(1.0 - 2.0 * t)) * 0.5 : (1.0 + sqrt(2.0 * t - 1.0)) * 0.5;
}

float easeInBack(float t) {
    return t * t * (2.70158 * t - 1.70158);
}

float easeOutBack(float t) {
    const float u = t - 1.0;
    return 1.0 + u * u * (2.70158 * u + 1.70158);
}

float easeInOutBack(float t) {
    if (t < 0.5) { return t * t * (7.0 * t - 2.5) * 2.0; }
    const float u = t - 1.0;
    return 1.0 + u * u * 2.0 * (7.0 * u + 2.5);
}

float easeInElastic(float t) {
    const float t2 = t * t;
    return t2 * t2 * sin(t * M_PI_F * 4.5);
}

float easeOutElastic(float t) {
    const float u2 = (t - 1.0) * (t - 1.0);
    return 1.0 - u2 * u2 * cos(t * M_PI_F * 4.5);
}

float easeInOutElastic(float t) {
    if (t < 0.45) {
        const float t2 = t * t;
        return 8.0 * t2 * t2 * sin(t * M_PI_F * 9.0);
    }
    if (t < 0.55) { return 0.5 + 0.75 * sin(t * M_PI_F * 4.0); }
    const float u2 = (t - 1.0) * (t - 1.0);
    return 1.0 - 8.0 * u2 * u2 * sin(t * M_PI_F * 9.0);
}

float easeInBounce(float t) {
    return pow(2.0, 6.0 * (t - 1.0)) * abs(sin(t * M_PI_F * 3.5));
}

float easeOutBounce(float t) {
    return 1.0 - pow(2.0, -6.0 * t) * abs(cos(t * M_PI_F * 3.5));
}

float easeInOutBounce(float t) {
    if (t < 0.5) { return 8.0 * pow(2.0, 8.0 * (t - 1.0)) * abs(sin(t * M_PI_F * 7.0)); }
    return 1.0 - 8.0 * pow(2.0, -8.0 * t) * abs(sin(t * M_PI_F * 7.0));
}

#endif
