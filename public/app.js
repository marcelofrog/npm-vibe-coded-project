const form = document.getElementById("bmi-form");
const heightInput = document.getElementById("height");
const weightInput = document.getElementById("weight");
const heightLabel = document.getElementById("height-label");
const weightLabel = document.getElementById("weight-label");
const result = document.getElementById("result");
const bmiValue = document.getElementById("bmi-value");
const bmiCategory = document.getElementById("bmi-category");
const bmiHint = document.getElementById("bmi-hint");
const unitButtons = document.querySelectorAll(".unit-btn");

let units = "metric";

const CATEGORIES = [
  {
    max: 18.5,
    key: "underweight",
    label: "Underweight",
    hint: "A BMI under 18.5 is considered underweight.",
  },
  {
    max: 25,
    key: "normal",
    label: "Normal weight",
    hint: "A BMI between 18.5 and 24.9 is considered a healthy range.",
  },
  {
    max: 30,
    key: "overweight",
    label: "Overweight",
    hint: "A BMI between 25 and 29.9 is considered overweight.",
  },
  {
    max: Infinity,
    key: "obese",
    label: "Obese",
    hint: "A BMI of 30 or higher is considered obese.",
  },
];

function setUnits(nextUnits) {
  units = nextUnits;
  unitButtons.forEach((button) => {
    button.classList.toggle("active", button.dataset.units === units);
  });

  if (units === "metric") {
    heightLabel.textContent = "Height (cm)";
    weightLabel.textContent = "Weight (kg)";
    heightInput.placeholder = "170";
    weightInput.placeholder = "70";
  } else {
    heightLabel.textContent = "Height (in)";
    weightLabel.textContent = "Weight (lb)";
    heightInput.placeholder = "67";
    weightInput.placeholder = "154";
  }

  result.classList.add("hidden");
}

function classifyBmi(bmi) {
  return CATEGORIES.find((category) => bmi < category.max);
}

function calculateBmi(height, weight) {
  if (units === "metric") {
    const heightMeters = height / 100;
    return weight / (heightMeters * heightMeters);
  }

  return (703 * weight) / (height * height);
}

unitButtons.forEach((button) => {
  button.addEventListener("click", () => setUnits(button.dataset.units));
});

form.addEventListener("submit", (event) => {
  event.preventDefault();

  const height = Number(heightInput.value);
  const weight = Number(weightInput.value);

  if (!Number.isFinite(height) || !Number.isFinite(weight) || height <= 0 || weight <= 0) {
    result.classList.remove("hidden");
    result.className = "result";
    bmiValue.textContent = "—";
    bmiCategory.textContent = "Invalid input";
    bmiHint.textContent = "Please enter positive numbers for height and weight.";
    return;
  }

  const bmi = calculateBmi(height, weight);
  const category = classifyBmi(bmi);

  result.classList.remove("hidden");
  result.className = `result ${category.key}`;
  bmiValue.textContent = bmi.toFixed(1);
  bmiCategory.textContent = category.label;
  bmiHint.textContent = category.hint;
});
