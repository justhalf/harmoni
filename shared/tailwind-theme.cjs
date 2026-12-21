const { day } = require('./theme.json');

module.exports = Object.fromEntries(
    Object.keys(day).map(name => [`harmoni-${name}`, `var(--harmoni-${name})`]),
);
