const express = require("express");
const path = require("path");

const PORT = process.env.PORT || 3000;
const app = express();

// Serve the UI (index.html, styles.css, app.js) from /public
app.use(express.static(path.join(__dirname, "public")));

app.listen(PORT, () => {
  console.log(`BMI Calculator running at http://localhost:${PORT}`);
});
